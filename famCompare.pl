#!/usr/bin/env perl

use strict;
use warnings;
use utf8;
use autodie;
use Getopt::Long qw(GetOptions);
use File::Spec;
use File::Slurp qw(read_file);
use JSON qw(encode_json decode_json);
use LWP::UserAgent;
use XML::Parser;
use IPC::System::Simple qw(capture);

$| = 1; # Flush stdout immediately

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
my $SHARES_JSON_PATH = '/home/timmccarthey/Public/shares.json';
my $OUTPUT_DIR        = '/home/timmccarthey/Public';

# Default Google Apps Script WebApp URL (from plex_config.py)
my $DEFAULT_WEBAPP_URL = 'https://script.google.com/macros/s/AKfycbxXvmcTYXmjoplW7PBvgPY3MeyZHZeHZH_OimOj7yTSxIUySC1Lh_ACGlfjIbQYlzQ1/exec';

# If plex_config.py exists, try to load GOOGLE_SHEET_WEBAPP_URL from it
my $WEBAPP_URL = $DEFAULT_WEBAPP_URL;
my $plex_cfg_path = '/home/timmccarthey/Public/plex_config.py';
if (-f $plex_cfg_path) {
    if (open(my $cfg_fh, '<', $plex_cfg_path)) {
        while (my $line = <$cfg_fh>) {
            if ($line =~ /GOOGLE_SHEET_WEBAPP_URL\s*=\s*['"]([^'"]+)['"]/) {
                $WEBAPP_URL = $1 if $1;
            }
        }
        close($cfg_fh);
    }
}

my $MOUNT_OPTS_TEMPLATE = join(',',
    'credentials=CREDS',
    'iocharset=utf8',
    'file_mode=0777',
    'dir_mode=0777',
    'soft',
    'noperm',
);

# CLI Flags
my $skip_mount   = 0;
my $keep_mounted = 0;
my $no_upload    = 0;
my $upload_only  = 0;
my $do_refresh   = 1;   # request a Plex library refresh before scanning (default: on)
my $refresh_set  = 0;   # true once --refresh/--no-refresh/--skip-refresh was given
my $ask_refresh  = 0;   # force the interactive question even if a flag was given
my $sort_by      = 'year-desc';
my $help         = 0;

GetOptions(
    'refresh!'                  => sub { $do_refresh = $_[1] ? 1 : 0; $refresh_set = 1 },
    'skip-refresh'              => sub { $do_refresh = 0; $refresh_set = 1 },
    'ask-refresh|prompt-refresh'=> \$ask_refresh,
    'skip-mount'                => \$skip_mount,
    'keep-mounted'              => \$keep_mounted,
    'no-upload'                 => \$no_upload,
    'upload-only|sheets-only'   => \$upload_only,
    'sort=s'                    => \$sort_by,
    'help|h'                    => \$help,
) or die "Usage: $0 [--refresh|--no-refresh|--skip-refresh] [--skip-mount] [--keep-mounted] [--no-upload] [--upload-only] [--sort=year-desc|year-asc|title]\n";

if ($help) {
    print "Usage: $0 [options]\n";
    print "  --upload-only   Upload existing CSVs directly to Google Sheets (skips mount/scan)\n";
    print "  --sort=METHOD   Sort order: 'year-desc' (default: newest first), 'year-asc', or 'title'\n";
    print "  --refresh       Ask each Plex server to refresh its libraries before scanning (default)\n";
    print "  --skip-refresh  Do not refresh Plex libraries; scan them as-is (alias: --no-refresh)\n";
    print "  --ask-refresh   Always ask 'Refresh now? [Y/n]' before scanning (ignored when piped)\n";
    print "  --skip-mount    Do not attempt to mount shares (assumes shares are mounted)\n";
    print "  --keep-mounted  Leave shares mounted after script completes\n";
    print "  --no-upload     Generate CSV files only without uploading to Google Sheets\n";
    print "  --help          Show this help message\n";
    exit 0;
}

# Load shares.json
die "Error: Shares config not found at $SHARES_JSON_PATH\n" unless -f $SHARES_JSON_PATH;
my $shares = decode_json(read_file($SHARES_JSON_PATH));

# Shared HTTP client (used for Plex API, TMDB API, and Google Sheets)
my $UA = LWP::UserAgent->new(timeout => 15, keep_alive => 4);
$UA->requests_redirectable(['GET', 'HEAD', 'POST']);

# Plex server config keyed by person name
my %plex_cfg = ();
if (exists $shares->{plex}) {
    for my $person (keys %{ $shares->{plex} }) {
        my $cfg   = $shares->{plex}{$person};
        my $token = $cfg->{token} // '';
        my $url   = $cfg->{url}   // '';
        $plex_cfg{$person} = { url => $url, token => $token }
            if $token && $url;
    }
}

# Returns true if a Plex token is configured for this person
sub has_plex { return exists $plex_cfg{ $_[0] } }

my @PEOPLE = qw(tim mike mom dennis);
my @COLUMNS_MOVIES = ('Title', 'Release_Date', 'Year', 'TMDB_ID', 'Watch_Options', 'Tim', 'Mike', 'Mom', 'Dennis', 'Total_Copies', 'Missing_From');
my @COLUMNS_SHOWS  = ('Title', 'Last_Episode_Air_Date', 'TMDB_ID', 'Watch_Options', 'Tim', 'Mike', 'Mom', 'Dennis', 'Total_Copies', 'Missing_From');

# Load release dates cache
my $DATES_FILE = '/home/timmccarthey/Public/movie_release_dates.json';
my %movie_dates;
if (-f $DATES_FILE) {
    eval {
        %movie_dates = %{ decode_json(read_file($DATES_FILE)) };
    };
}

# TMDB API key (loaded from plex_config.py)
my $TMDB_API_KEY = '';
if (-f $plex_cfg_path) {
    if (open(my $cfg_fh, '<', $plex_cfg_path)) {
        while (my $line = <$cfg_fh>) {
            if ($line =~ /TMDB_API_KEY\s*=\s*['"]([^'"]+)['"]/) {
                $TMDB_API_KEY = $1 if $1;
            }
        }
        close($cfg_fh);
    }
}
my $dates_cache_dirty = 0;    # track whether we need to save the cache

# TMDB watch-provider cache (US availability; refreshed only for uncached titles)
my $WATCH_CACHE_FILE = '/home/timmccarthey/Public/tmdb_watch_options.json';
my %watch_cache;
if (-f $WATCH_CACHE_FILE) {
    eval { %watch_cache = %{ decode_json(read_file($WATCH_CACHE_FILE)) }; };
}
my $watch_cache_dirty = 0;
my $SHOW_DATES_FILE = '/home/timmccarthey/Public/tv_last_episode_dates.json';
my %show_dates;
if (-f $SHOW_DATES_FILE) {
    eval { %show_dates = %{ decode_json(read_file($SHOW_DATES_FILE)) }; };
}
my $show_dates_dirty = 0;

# ---------------------------------------------------------------------------
# Mount / Unmount Helpers
# ---------------------------------------------------------------------------
sub is_mounted {
    my ($path) = @_;
    return 0 unless defined $path && -d $path;
    return system('mountpoint', '-q', $path) == 0;
}

# Resolve directory to scan for a person's media type
sub get_scan_directory {
    my ($person, $type) = @_; # $type is 'movies' or 'shows'
    
    # Special check for Tim: if local NFS mount /Volumes/docker is active, prefer it
    if ($person eq 'tim') {
        my $nfs_path = ($type eq 'movies')
            ? '/Volumes/docker/Plex/Movies/DVD'
            : '/Volumes/docker/Plex/Shows/RecordedTV';
        return $nfs_path if -d $nfs_path;
    }

    my $key = "$person-$type";
    if (exists $shares->{$key} && defined $shares->{$key}{mount}) {
        return $shares->{$key}{mount};
    }

    return '';
}

sub mount_share {
    my ($key) = @_;
    my $cfg = $shares->{$key} or die "Share '$key' not found in shares.json\n";
    my $mount = $cfg->{mount};

    # If already mounted or handled via NFS for Tim, skip
    if ($key =~ /^tim-/ && -d '/Volumes/docker/Plex') {
        my $nfs_check = ($key eq 'tim-movies')
            ? '/Volumes/docker/Plex/Movies/DVD'
            : '/Volumes/docker/Plex/Shows/RecordedTV';
        if (-d $nfs_check) {
            print "  [OK] Tim media accessible via local NFS ($nfs_check)\n";
            return;
        }
    }

    if (is_mounted($mount)) {
        print "  [OK] $key already mounted at $mount\n";
        return;
    }

    my $opts = $MOUNT_OPTS_TEMPLATE;
    $opts =~ s/CREDS/$cfg->{creds}/;

    print "  [MOUNTING] $key -> $mount ...\n";
    eval {
        capture('sudo', 'mount', '-t', 'cifs', $cfg->{share}, $mount, '-o', $opts);
    };

    if (is_mounted($mount)) {
        print "  [SUCCESS] $key mounted.\n";
    } else {
        warn "  [ERROR] Failed to mount $key!\n";
    }
}

# Run umount quietly -- suppresses stderr so "target is busy" noise from
# failed attempts doesn't leak to the terminal before our retry/lazy logic.
sub _run_umount {
    my (@args) = @_;
    open(my $saved_err, '>&', \*STDERR) or die "Cannot dup STDERR: $!";
    open(STDERR, '>', '/dev/null')       or die "Cannot redirect STDERR: $!";
    my $ok = eval { capture('sudo', 'umount', @args); 1 };
    open(STDERR, '>&', $saved_err)       or die "Cannot restore STDERR: $!";
    return $ok;
}

sub unmount_share {
    my ($key) = @_;
    my $cfg = $shares->{$key} or return;
    my $mount = $cfg->{mount};

    return unless is_mounted($mount);

    # Step away from any mounted path before unmounting -- a process whose
    # CWD sits on (or under) the mount point will prevent umount from
    # succeeding even if no files are open.  chdir here covers this Perl
    # process; the -l (lazy) fallback below handles the case where the
    # *parent* shell's CWD is inside the mount.
    chdir('/');

    print "  [UNMOUNTING] $key ...\n";

    # First attempt: clean unmount
    _run_umount($mount);
    return unless is_mounted($mount);

    # Second attempt after a short pause (lets any background I/O settle)
    sleep 2;
    _run_umount($mount);
    return unless is_mounted($mount);

    # Final fallback: lazy unmount -- detaches immediately, kernel cleans up
    # once all file handles are closed (e.g. parent shell cwd inside the mount)
    print "  [WARN] Share $key still busy -- falling back to lazy unmount (-l)...\n";
    _run_umount('-l', $mount);
    if (is_mounted($mount)) {
        warn "  [ERROR] Could not unmount $key ($mount)\n";
    }
}

# ---------------------------------------------------------------------------
# TMDB API Release Date Fetcher
# ---------------------------------------------------------------------------
sub fetch_tmdb_release_date {
    my ($tmdb_id) = @_;
    return '' unless $tmdb_id && $TMDB_API_KEY;

    my $url = "https://api.themoviedb.org/3/movie/$tmdb_id?api_key=$TMDB_API_KEY";
    my $resp = $UA->get($url);
    return '' unless $resp->is_success;

    my $data = eval { decode_json($resp->decoded_content) };
    return '' if $@ || !$data;

    return $data->{release_date} || '';
}

sub fetch_watch_options {
    my ($tmdb_id, $media_type) = @_;
    return '' unless $tmdb_id && $TMDB_API_KEY;
    my $cache_key = ($media_type eq 'movies' ? 'movie_' : 'tv_') . $tmdb_id;
    return $watch_cache{$cache_key} if exists $watch_cache{$cache_key};

    my $endpoint = $media_type eq 'movies' ? 'movie' : 'tv';
    my $url = "https://api.themoviedb.org/3/$endpoint/$tmdb_id/watch/providers?api_key=$TMDB_API_KEY";
    my $resp = $UA->get($url);
    return '' unless $resp->is_success;
    my $data = eval { decode_json($resp->decoded_content) };
    return '' if $@ || !$data;

    my $us = $data->{results}{US} || {};
    my %names;
    for my $kind (qw(free flatrate ads rent buy)) {
        for my $provider (@{ $us->{$kind} || [] }) {
            $names{$provider->{provider_name}} = 1 if $provider->{provider_name};
        }
    }
    my $options = join(', ', sort keys %names);
    $watch_cache{$cache_key} = $options;
    $watch_cache_dirty = 1;
    return $options;
}

sub fetch_last_episode_air_date {
    my ($tmdb_id) = @_;
    return '' unless $tmdb_id && $TMDB_API_KEY;
    my $cached_date = $show_dates{$tmdb_id} || '';

    my $url = "https://api.themoviedb.org/3/tv/$tmdb_id?api_key=$TMDB_API_KEY";
    my $resp = $UA->get($url);
    return $cached_date unless $resp->is_success;
    my $data = eval { decode_json($resp->decoded_content) };
    return $cached_date if $@ || !$data;

    my $date = $data->{last_episode_to_air}{air_date} || '';
    $show_dates{$tmdb_id} = $date;
    $show_dates_dirty = 1;
    return $date;
}

# ---------------------------------------------------------------------------
# Normalization & Metadata Parsing
# ---------------------------------------------------------------------------
sub clean_name {
    my ($name) = @_;
    return "" unless defined $name;
    $name = lc($name);
    $name =~ s/\((19|20)\d{2}\)//g;  # Remove (YYYY)
    $name =~ s/\b(19|20)\d{2}\b//g;  # Remove YYYY
    $name =~ s/\{tmdb-\d+\}//g;      # Remove {tmdb-ID}
    $name =~ s/[^a-z0-9]//g;         # Remove symbols/spaces
    return $name;
}

sub extract_info {
    my ($raw) = @_;
    my $tmdb_id = '';
    my $year = '';

    if ($raw =~ /\{tmdb-(\d+)\}/i) {
        $tmdb_id = $1;
    }
    if ($raw =~ /\b(19\d{2}|20\d{2})\b/) {
        $year = $1;
    }

    my $display_title = $raw;
    $display_title =~ s/\{tmdb-\d+\}//g;
    $display_title =~ s/^\s+|\s+$//g;

    return ($display_title, $year, $tmdb_id);
}

sub register_item {
    my ($hash_ref, $folder_name) = @_;
    my ($disp, $year, $tmdb) = extract_info($folder_name);
    my $ckey = $tmdb ? "tmdb_$tmdb" : clean_name($folder_name);

    return if $ckey eq '';

    # Store or enrich item information
    if (!exists $hash_ref->{$ckey}) {
        $hash_ref->{$ckey} = {
            display => $disp,
            year    => $year,
            tmdb    => $tmdb,
        };
    } else {
        $hash_ref->{$ckey}{tmdb} ||= $tmdb;
        $hash_ref->{$ckey}{year} ||= $year;
    }
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Plex API Scanner
# ---------------------------------------------------------------------------

# Parse a Plex XML response into a list of attribute hashrefs for the given element name(s).
# Returns arrayref of hashrefs, one per matched element.
sub _plex_parse_elements {
    my ($xml_text, @tags) = @_;
    my %want = map { $_ => 1 } @tags;
    my @results;

    my $p = XML::Parser->new(
        Handlers => {
            Start => sub {
                my ($expat, $tag, %attrs) = @_;
                push @results, { _tag => $tag, %attrs } if $want{$tag};
            },
        }
    );
    eval { $p->parse($xml_text) };
    warn "  [PLEX] XML parse error: $@\n" if $@;
    return \@results;
}

# Fetch all section IDs of a given type ('movie' or 'show') from a Plex server
sub plex_section_ids {
    my ($person, $type) = @_;   # $type: 'movie' or 'show'
    my $cfg = $plex_cfg{$person} or return ();
    my $url = "$cfg->{url}/library/sections?X-Plex-Token=$cfg->{token}";

    my $resp = $UA->get($url);
    unless ($resp->is_success) {
        warn "  [PLEX] Cannot reach $person\'s server: " . $resp->status_line . "\n";
        return ();
    }

    my $elems = _plex_parse_elements($resp->decoded_content, 'Directory');
    return map  { $_->{key} }
           grep {
               my $elem_type  = $_->{type}  // '';
               my $elem_title = $_->{title} // '';
               # Exclude Tim's "Workouts" library (and any workout sections)
               ($elem_type eq $type) && ($elem_title !~ /workout/i)
           }
           @$elems;
}

# Scan a Plex library section and return items as a hash (same shape as scan_library)
sub scan_plex_section {
    my ($person, $section_id) = @_;
    my $cfg = $plex_cfg{$person} or return {};
    my %found;

    my $url = "$cfg->{url}/library/sections/$section_id/all?includeGuids=1&X-Plex-Token=$cfg->{token}";
    my $resp = $UA->get($url);
    unless ($resp->is_success) {
        warn "  [PLEX] Section $section_id fetch failed for $person: " . $resp->status_line . "\n";
        return \%found;
    }

    # Parse the Plex XML response with a regex-based approach.
    # XML::Parser (expat) can choke on certain encodings or large responses from
    # some Plex versions, so we extract only the attributes we need directly.
    # We scan for <Video ...> / <Directory ...> opener tags to get title/year/key,
    # then collect any <Guid id="tmdb://NNN"/> children that follow before the
    # matching </Video> or </Directory> close tag.
    my %items;  # ratingKey -> { title, year, tmdb }
    my $xml = $resp->decoded_content;

    # Decode HTML/XML numeric entities that Plex embeds in attribute values
    # (e.g. &#39; for apostrophe, &amp; for &, &quot; for ")
    sub _decode_xml_entities {
        my ($s) = @_;
        $s =~ s/&#(\d+);/chr($1)/ge;
        $s =~ s/&#x([0-9a-fA-F]+);/chr(hex($1))/ge;
        $s =~ s/&amp;/&/g;
        $s =~ s/&lt;/</g;
        $s =~ s/&gt;/>/g;
        $s =~ s/&quot;/"/g;
        $s =~ s/&apos;/'/g;
        return $s;
    }

    # Split on Video/Directory blocks to process one item at a time
    while ($xml =~ /<(Video|Directory)\s([^>]*?)(?:\/>|>(.*?)<\/\1>)/gsi) {
        my ($tag, $attrs_str, $inner) = ($1, $2, $3 // '');

        # Extract ratingKey, title, year from the opening tag's attributes
        my ($key)   = ($attrs_str =~ /\bratingKey="([^"]+)"/);
        my ($title) = ($attrs_str =~ /\btitle="([^"]+)"/);
        my ($year)  = ($attrs_str =~ /\byear="([^"]+)"/);
        next unless defined $key && defined $title;
        $year //= '';
        $title = _decode_xml_entities($title);

        # Extract TMDB ID from <Guid id="tmdb://NNN"/> children in $inner
        my $tmdb = '';
        while ($inner =~ /<Guid\s[^>]*\bid="tmdb:\/\/(\d+)"/gi) {
            $tmdb = $1;
            last;
        }

        $items{$key} = { title => $title, year => $year, tmdb => $tmdb };
    }

    for my $k (keys %items) {
        my $item  = $items{$k};
        my $title = $item->{title};
        my $year  = $item->{year};
        my $tmdb  = $item->{tmdb};

        my $ckey = $tmdb ? "tmdb_$tmdb" : clean_name("$title $year");
        next if $ckey eq '';

        $found{$ckey} //= { display => $title, year => $year, tmdb => $tmdb };
        $found{$ckey}{tmdb} ||= $tmdb;
        $found{$ckey}{year} ||= $year;
    }

    return \%found;
}

# Scan all movie or show sections for a person via the Plex API
sub scan_plex_library {
    my ($person, $type) = @_;   # $type: 'movies' or 'shows'
    my $plex_type = ($type eq 'movies') ? 'movie' : 'show';
    my %combined;

    my @section_ids = plex_section_ids($person, $plex_type);
    unless (@section_ids) {
        warn "  [PLEX] No $type sections found for $person\n";
        return \%combined;
    }

    for my $sid (@section_ids) {
        my $items = scan_plex_section($person, $sid);
        for my $k (keys %$items) {
            $combined{$k} //= $items->{$k};
            $combined{$k}{tmdb} ||= $items->{$k}{tmdb};
            $combined{$k}{year} ||= $items->{$k}{year};
        }
    }

    return \%combined;
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Directory Scanning
# ---------------------------------------------------------------------------
sub scan_library {
    my ($root_dir, $is_movies) = @_;
    my %found;

    unless (-d $root_dir) {
        warn "  [SKIP] Directory does not exist: $root_dir\n";
        return \%found;
    }

    opendir(my $dh, $root_dir) or do {
        warn "  [ERROR] Cannot open $root_dir: $!\n";
        return \%found;
    };
    my @entries = grep { $_ !~ /^\./ && $_ !~ /^(\@eaDir|\#recycle|\.sync|lost\+found)$/ } readdir($dh);
    closedir($dh);

    for my $entry (@entries) {
        my $path = File::Spec->catdir($root_dir, $entry);
        next unless -d $path;

        # Skip workout directories (e.g., Tim's Workouts)
        next if $entry =~ /workout/i;

        # Check if entry is a genre/category folder (e.g., Action, Comedy Movies)
        # Category folders typically lack year tags like (1999) and tmdb tags
        if ($is_movies && !($entry =~ /\((19|20)\d{2}\)/ || $entry =~ /\{tmdb-\d+\}/)) {
            if (opendir(my $subdh, $path)) {
                my @subentries = grep { $_ !~ /^\./ && $_ !~ /^(\@eaDir|\#recycle|\.sync)$/ } readdir($subdh);
                closedir($subdh);
                for my $subentry (@subentries) {
                    next if $subentry =~ /workout/i;
                    my $subpath = File::Spec->catdir($path, $subentry);
                    next unless -d $subpath;
                    register_item(\%found, $subentry);
                }
            }
        } else {
            register_item(\%found, $entry);
        }
    }

    return \%found;
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Comparison Matrix Builder
# ---------------------------------------------------------------------------
sub build_comparison {
    my ($media_type, $per_person_data) = @_;
    my %master_index;

    # Aggregate all items
    for my $p (@PEOPLE) {
        my $items = $per_person_data->{$p} || {};
        for my $k (keys %$items) {
            # Skip Tim's Workouts
            if ($p eq 'tim' && (($items->{$k}{display} // '') =~ /workout/i)) {
                next;
            }

            if (!exists $master_index{$k}) {
                $master_index{$k} = {
                    display  => $items->{$k}{display},
                    year     => $items->{$k}{year},
                    tmdb     => $items->{$k}{tmdb},
                    presence => {},
                };
            } else {
                $master_index{$k}{tmdb} ||= $items->{$k}{tmdb};
                $master_index{$k}{year} ||= $items->{$k}{year};
            }
            $master_index{$k}{presence}{$p} = 1;
        }
    }

    # Lookup release dates for movies (from cache, then TMDB API for missing)
    if ($media_type eq 'movies') {
        my @need_fetch;  # items needing a TMDB API lookup
        for my $k (keys %master_index) {
            my $tmdb = $master_index{$k}{tmdb} || '';
            my $clean_t = clean_name($master_index{$k}{display});
            my $rd = '';
            if ($tmdb && exists $movie_dates{"tmdb_$tmdb"}) {
                $rd = $movie_dates{"tmdb_$tmdb"};
            } elsif ($clean_t && exists $movie_dates{$clean_t}) {
                $rd = $movie_dates{$clean_t};
            }
            if (!$rd && $tmdb) {
                push @need_fetch, $k;
            } else {
                $master_index{$k}{release_date} = $rd || ($master_index{$k}{year} ? "$master_index{$k}{year}" : '');
            }
        }

        # Fetch missing release dates from TMDB API
        if (@need_fetch && $TMDB_API_KEY) {
            printf "  Fetching %d missing release dates from TMDB...\n", scalar @need_fetch;
            my ($fetched, $done) = (0, 0);
            for my $k (@need_fetch) {
                my $tmdb = $master_index{$k}{tmdb};
                my $rd = fetch_tmdb_release_date($tmdb);
                if ($rd && length($rd) > 4) {
                    $movie_dates{"tmdb_$tmdb"} = $rd;
                    $movie_dates{clean_name($master_index{$k}{display})} = $rd;
                    $dates_cache_dirty = 1;
                    $master_index{$k}{release_date} = $rd;
                    $fetched++;
                } else {
                    $master_index{$k}{release_date} = $master_index{$k}{year} || '';
                }
                $done++;
                printf "    ... %d/%d\n", $done, scalar @need_fetch if $done % 100 == 0;
            }
            printf "  Fetched %d/%d release dates from TMDB\n", $fetched, scalar @need_fetch;
        } else {
            for my $k (@need_fetch) {
                $master_index{$k}{release_date} = $master_index{$k}{year} || '';
            }
        }
    }

    # Add current US streaming/rental/purchase providers where TMDB has an ID.
    for my $k (keys %master_index) {
        my $tmdb = $master_index{$k}{tmdb} || '';
        $master_index{$k}{watch_options} = fetch_watch_options($tmdb, $media_type) if $tmdb;
        if ($media_type eq 'shows' && $tmdb) {
            $master_index{$k}{last_episode_air_date} = fetch_last_episode_air_date($tmdb);
        }
    }

    # Sort Tim's titles first, then by release date / last episode air date.
    my @sorted_keys = sort {
        my $tim_a = $master_index{$a}{presence}{tim} ? 1 : 0;
        my $tim_b = $master_index{$b}{presence}{tim} ? 1 : 0;
        return $tim_b <=> $tim_a if $tim_a != $tim_b;

        if ($media_type eq 'movies') {
            my $ra = $master_index{$a}{release_date} || $master_index{$a}{year} || '';
            my $rb = $master_index{$b}{release_date} || $master_index{$b}{year} || '';
            my $s_ra = (length($ra) == 4) ? "$ra-00-00" : $ra;
            my $s_rb = (length($rb) == 4) ? "$rb-00-00" : $rb;
            if ($s_ra ne $s_rb) {
                return ($sort_by =~ /asc/i) ? ($s_ra cmp $s_rb) : ($s_rb cmp $s_ra);
            }
        } else {
            my $da = $master_index{$a}{last_episode_air_date} || '';
            my $db = $master_index{$b}{last_episode_air_date} || '';
            if ($da ne $db) {
                return ($sort_by =~ /asc/i) ? ($da cmp $db) : ($db cmp $da);
            }
        }
        return lc($master_index{$a}{display}) cmp lc($master_index{$b}{display});
    } keys %master_index;

    # Format rows
    my @rows;
    for my $k (@sorted_keys) {
        my $info = $master_index{$k};
        my %row = (
            'Title'    => $info->{display},
            'Year'     => $info->{year} || '',
            'TMDB_ID'  => $info->{tmdb} || '',
            'Watch_Options' => $info->{watch_options} || '',
        );

        if ($media_type eq 'movies') {
            $row{'Release_Date'} = $info->{release_date} || $info->{year} || '';
        } else {
            $row{'Last_Episode_Air_Date'} = $info->{last_episode_air_date} || '';
        }

        my $count = 0;
        my @missing_from;
        for my $p (@PEOPLE) {
            my $col = ucfirst($p);
            if ($info->{presence}{$p}) {
                $row{$col} = 'YES';
                $count++;
            } else {
                $row{$col} = 'NO';
                push @missing_from, $col;
            }
        }

        $row{'Total_Copies'} = $count;
        $row{'Missing_From'} = join(', ', @missing_from);

        # TMDB Hyperlink formula for Google Sheets
        if ($info->{tmdb}) {
            my $url_type = ($media_type eq 'movies') ? 'movie' : 'tv';
            my $url = "https://www.themoviedb.org/$url_type/$info->{tmdb}";
            my $esc_title = $info->{display};
            $esc_title =~ s/"/""/g;
            $row{'Title'} = qq|=HYPERLINK("$url","$esc_title")|;
        }

        push @rows, \%row;
    }

    return \@rows;
}

sub sort_rows {
    my ($rows) = @_;
    for my $r (@$rows) {
        next if exists $r->{Release_Date};
        $r->{Last_Episode_Air_Date} ||= fetch_last_episode_air_date($r->{TMDB_ID} || '');
    }
    return [
        sort {
            my $tim_a = (($a->{Tim} // '') eq 'YES') ? 1 : 0;
            my $tim_b = (($b->{Tim} // '') eq 'YES') ? 1 : 0;
            return $tim_b <=> $tim_a if $tim_a != $tim_b;

            my $da = $a->{Last_Episode_Air_Date} || $a->{Year} || '';
            my $db = $b->{Last_Episode_Air_Date} || $b->{Year} || '';
            if ($da ne $db) {
                return ($sort_by =~ /asc/i) ? ($da cmp $db) : ($db cmp $da);
            }
            return lc($a->{Title} // '') cmp lc($b->{Title} // '');
        } @$rows
    ];
}

sub sort_movie_rows {
    my ($rows) = @_;
    for my $r (@$rows) {
        unless ($r->{Release_Date} && length($r->{Release_Date}) > 4) {
            my $tmdb = $r->{TMDB_ID} || '';
            my $title = $r->{Title} || '';
            $title =~ s/^=HYPERLINK\("[^"]*",\s*"([^"]+)"\)$/$1/; # strip hyperlink
            my $clean_t = clean_name($title);
            my $rd = '';
            if ($tmdb && exists $movie_dates{"tmdb_$tmdb"}) {
                $rd = $movie_dates{"tmdb_$tmdb"};
            } elsif ($clean_t && exists $movie_dates{$clean_t}) {
                $rd = $movie_dates{$clean_t};
            }
            $r->{Release_Date} = $rd || ($r->{Year} ? "$r->{Year}" : '');
        }
    }

    return [
        sort {
            my $tim_a = (($a->{Tim} // '') eq 'YES') ? 1 : 0;
            my $tim_b = (($b->{Tim} // '') eq 'YES') ? 1 : 0;
            return $tim_b <=> $tim_a if $tim_a != $tim_b;

            my $ra = $a->{Release_Date} || $a->{Year} || '';
            my $rb = $b->{Release_Date} || $b->{Year} || '';
            my $s_ra = (length($ra) == 4) ? "$ra-00-00" : $ra;
            my $s_rb = (length($rb) == 4) ? "$rb-00-00" : $rb;
            if ($s_ra ne $s_rb) {
                return ($sort_by =~ /asc/i) ? ($s_ra cmp $s_rb) : ($s_rb cmp $s_ra);
            }
            return lc($a->{Title} // '') cmp lc($b->{Title} // '');
        } @$rows
    ];
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# CSV Exporter
# ---------------------------------------------------------------------------
sub export_csv {
    my ($filename, $rows, $cols_ref) = @_;
    my @headers = $cols_ref ? @$cols_ref : @COLUMNS_MOVIES;
    open(my $fh, '>:encoding(UTF-8)', $filename) or die "Cannot write $filename: $!\n";

    print $fh join(',', @headers) . "\n";

    for my $r (@$rows) {
        my @line;
        for my $h (@headers) {
            my $val = $r->{$h} // '';
            $val =~ s/"/""/g;
            push @line, qq|"$val"|;
        }
        print $fh join(',', @line) . "\n";
    }
    close($fh);
    print "  [SAVED] $filename (" . scalar(@$rows) . " items)\n";
}

sub parse_csv_line {
    my $line = shift;
    my @fields = ();
    while ($line =~ /\s*(?:"([^"]*(?:""[^"]*)*)"|([^,]*))\s*(?:,|$)/g) {
        my $val = (defined $1) ? $1 : $2;
        if (defined $1) { $val =~ s/""/"/g; }
        push @fields, $val;
        last if pos($line) >= length($line);
    }
    return @fields;
}

sub parse_csv_file {
    my ($file) = @_;
    die "CSV file not found: $file\n" unless -f $file;
    open(my $fh, '<:encoding(UTF-8)', $file) or die "Cannot read $file: $!\n";
    my $header_line = <$fh>;
    chomp $header_line;
    my @headers = parse_csv_line($header_line);
    my @rows;
    while (my $line = <$fh>) {
        chomp $line;
        next if $line =~ /^\s*$/;
        my @vals = parse_csv_line($line);
        my %row;
        for my $i (0 .. $#headers) {
            $row{$headers[$i]} = $vals[$i] // '';
        }
        push @rows, \%row;
    }
    close($fh);
    return \@rows;
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Google Sheets Uploader
# ---------------------------------------------------------------------------
sub upload_to_sheets {
    my ($media_type, $rows, $cols_ref) = @_;
    return if $no_upload;
    unless ($WEBAPP_URL) {
        print "Skipping Google Sheets upload (WEBAPP_URL not set).\n";
        return;
    }

    my @headers = $cols_ref ? @$cols_ref : (($media_type eq 'movies') ? @COLUMNS_MOVIES : @COLUMNS_SHOWS);
    print "Uploading $media_type comparison to Google Sheets...\n";

    my %col_order;
    for my $i (0 .. $#headers) { $col_order{$headers[$i]} = $i; }

    my $json_coder = JSON->new->utf8->sort_by(sub {
        my $oa = $col_order{$JSON::PP::a} // 99;
        my $ob = $col_order{$JSON::PP::b} // 99;
        return $oa <=> $ob if $oa != $ob;
        return $JSON::PP::a cmp $JSON::PP::b;
    });

    my $payload = $json_coder->encode({
        type    => "comparison_$media_type",
        headers => \@headers,
        data    => $rows,
    });

    my $response = $UA->post(
        $WEBAPP_URL,
        'Content-Type' => 'application/json',
        Content        => $payload,
    );

    if ($response->is_success) {
        my $content = $response->decoded_content;
        print "  [SHEETS API] $content\n";
    } else {
        warn "  [SHEETS ERROR] Upload failed: " . $response->status_line . "\n";
    }
}

sub copy_csvs_to_data_vm {
    my @csv_files = glob(File::Spec->catfile($OUTPUT_DIR, 'comparison_*csv'));
    return unless @csv_files;

    print "Copying comparison CSVs to data VM...\n";
    system('scp', '-P', '22', @csv_files,
        'timmccarthey@100.70.58.74:/home/timmccarthey/data/') == 0
        or warn "  [SCP ERROR] Failed to copy comparison CSVs (exit status: $?).\n";
}

sub warn_duplicate_titles {
    my (@lists) = @_;
    my %by_title;

    for my $list (@lists) {
        my ($media_type, $rows) = @$list;
        for my $row (@$rows) {
            my $title = $row->{Title} // '';
            $title =~ s/^=HYPERLINK\("[^"]*",\s*"(.*)"\)$/$1/;
            $title =~ s/""/"/g;
            my $key = clean_name($title);
            next unless $key;
            push @{ $by_title{$key} }, {
                title => $title,
                type  => $media_type,
                year  => $row->{Year} // '',
                tmdb  => $row->{TMDB_ID} // '',
            };
        }
    }

    for my $key (sort keys %by_title) {
        my $matches = $by_title{$key};
        next unless @$matches > 1;
        my $title = $matches->[0]{title};
        print "  [DUPLICATE TITLE WARNING] '$title' appears " . scalar(@$matches) . " times in the overall list:\n";
        for my $match (@$matches) {
            my $details = ucfirst($match->{type});
            $details .= " ($match->{year})" if $match->{year};
            $details .= " [TMDB $match->{tmdb}]" if $match->{tmdb};
            print "    - $details\n";
        }
    }
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Main Execution
# ---------------------------------------------------------------------------
print "=" x 70 . "\n";
print " Four Locations Media Comparator (Tim, Mom, Dennis, Mike)\n";
print "=" x 70 . "\n\n";

# Upload-only mode: skip mounting and scanning, directly upload existing CSVs
if ($upload_only) {
    print "--- Upload Only Mode: Reading Existing CSV Reports ---\n";
    my $movies_csv = File::Spec->catfile($OUTPUT_DIR, 'comparison_movies.csv');
    my $shows_csv  = File::Spec->catfile($OUTPUT_DIR, 'comparison_tv_shows.csv');

    die "Error: $movies_csv not found! Run without --upload-only first.\n" unless -f $movies_csv;
    die "Error: $shows_csv not found! Run without --upload-only first.\n" unless -f $shows_csv;

    my $movie_rows = sort_movie_rows(parse_csv_file($movies_csv));
    my $show_rows  = sort_rows(parse_csv_file($shows_csv));
    warn_duplicate_titles(['movies', $movie_rows], ['TV shows', $show_rows]);

    printf "  Loaded and sorted %d movies from %s (by Release Date)\n", scalar(@$movie_rows), $movies_csv;
    printf "  Loaded and sorted %d shows from %s (by Year)\n", scalar(@$show_rows), $shows_csv;
    print "\n";

    # Update local CSV files with the new sort order and columns
    export_csv($movies_csv, $movie_rows, \@COLUMNS_MOVIES);
    export_csv($shows_csv,  $show_rows,  \@COLUMNS_SHOWS);
    print "\n";

    print "--- Exporting to Google Sheets ---\n";
    upload_to_sheets('movies', $movie_rows, \@COLUMNS_MOVIES);
    upload_to_sheets('shows',  $show_rows,  \@COLUMNS_SHOWS);
    copy_csvs_to_data_vm();

    print "\nCompleted successfully!\n";
    exit 0;
}

# Ask each Plex server to refresh its libraries before scanning. These are the
# server addresses supplied for the refresh requests; tokens remain in
# shares.json alongside the normal Plex configuration. Deduplicate by server
# so a server shared by multiple people is only refreshed once, then wait for
# Plex's refresh activities to finish (up to 30 minutes).
sub refresh_plex_libraries {
    my %refresh_url = (
        tim    => 'http://100.71.174.23:32400',
        mike   => 'http://100.124.129.63:32400',
        mom    => 'http://100.123.16.36:32400',
        dennis => 'http://100.91.242.99:32400',
    );
    my (%refreshed, %waiting);

    print "--- Refreshing Plex Libraries ---\n";
    for my $person (@PEOPLE) {
        next unless has_plex($person);
        my $cfg = $plex_cfg{$person};
        my $server = $refresh_url{$person} // $cfg->{url};
        my $key = "$server\n$cfg->{token}";
        next if $refreshed{$key}++;

        my $url = "$server/library/sections/all/refresh?X-Plex-Token=$cfg->{token}";
        my $resp = $UA->get($url);
        if ($resp->is_success) {
            print "  [OK] Refresh requested for " . ucfirst($person) . " ($server)\n";
            $waiting{$key} = { person => $person, server => $server, token => $cfg->{token} };
        } else {
            warn "  [PLEX] Refresh request failed for " . ucfirst($person) . ": "
                . $resp->status_line . "\n";
        }
    }

    if (%waiting) {
        my $deadline = time + 1800;
        my $poll_interval = 15;
        print "Waiting for Plex library refreshes to finish (checking every $poll_interval seconds)...\n";
        sleep 3; # Give Plex a moment to register the refresh activity.

        while (%waiting && time < $deadline) {
            for my $key (keys %waiting) {
                my $server = $waiting{$key}{server};
                my $token  = $waiting{$key}{token};
                my $url = "$server/activities?X-Plex-Token=$token";
                my $resp = $UA->get($url);

                unless ($resp->is_success) {
                    warn "  [PLEX] Cannot check refresh status for $server: "
                        . $resp->status_line . "; continuing without waiting for this server\n";
                    delete $waiting{$key};
                    next;
                }

                my $activities = _plex_parse_elements($resp->decoded_content, 'Activity');
                my @refreshing = grep {
                    (($_->{type} // '') . ' ' . ($_->{title} // '')) =~ /refresh/i
                } @$activities;
                unless (@refreshing) {
                    print "  [OK] Refresh complete for $waiting{$key}{person} ($server)\n";
                    delete $waiting{$key};
                }
            }
            sleep $poll_interval if %waiting && time < $deadline;
        }

        if (%waiting) {
            warn "  [PLEX] Timed out waiting for refreshes after 30 minutes; continuing with the comparison\n";
            for my $entry (values %waiting) {
                warn "  [PLEX] Still refreshing: $entry->{person} ($entry->{server})\n";
            }
        }
    }
    print "\n";
}

# Decide whether to refresh Plex libraries. Precedence:
#   1. --refresh / --no-refresh / --skip-refresh given  -> use it, no question
#   2. --ask-refresh given, or stdin is a terminal      -> ask "Refresh now? [Y/n]"
#   3. stdin is not a terminal (cron, pipe, wrapper)    -> use the default (refresh)
sub decide_refresh {
    return $do_refresh if $refresh_set && !$ask_refresh;
    return $do_refresh unless $ask_refresh || -t STDIN;

    print "Refresh Plex libraries before scanning? [Y/n]: ";
    my $answer = <STDIN>;
    return $do_refresh unless defined $answer;    # EOF / ^D -> default
    $answer =~ s/^\s+|\s+$//g;

    return $do_refresh if $answer eq '';          # bare Enter -> default
    return 1 if $answer =~ /\Ay(es)?\z/i;
    return 0 if $answer =~ /\An(o)?\z/i;

    warn "  [WARN] Unrecognized answer '$answer'; defaulting to "
        . ($do_refresh ? 'refresh' : 'skip') . "\n";
    return $do_refresh;
}

my $refresh_now = decide_refresh();

if ($refresh_now) {
    refresh_plex_libraries();
} else {
    print "--- Skipping Plex library refresh (--skip-refresh) ---\n\n";
}

# Step 1: Mount Shares (only for people without a Plex token configured)
unless ($skip_mount) {
    print "--- Step 1: Mounting Remote Tailscale & Local Shares ---\n";
    my $any_mounted = 0;
    for my $p (@PEOPLE) {
        if (has_plex($p)) {
            print "  [PLEX] $p -- using Plex API, skipping CIFS mount\n";
        } else {
            mount_share("$p-movies");
            mount_share("$p-shows");
            $any_mounted = 1;
        }
    }
    print "  (All people have Plex configured -- no CIFS mounts needed)\n" unless $any_mounted;
    print "\n";
}

# Step 2: Scan Libraries
my %movie_scan;
my %show_scan;

print "--- Step 2: Scanning Media Libraries across Four Locations ---\n";
for my $p (@PEOPLE) {
    if (has_plex($p)) {
        # --- Plex API path ---
        print "Scanning " . ucfirst($p) . " Movies via Plex API ($plex_cfg{$p}{url})...\n";
        $movie_scan{$p} = scan_plex_library($p, 'movies');
        printf "  Found %d movie titles\n", scalar(keys %{ $movie_scan{$p} });

        print "Scanning " . ucfirst($p) . " Shows via Plex API ($plex_cfg{$p}{url})...\n";
        $show_scan{$p} = scan_plex_library($p, 'shows');
        printf "  Found %d TV show titles\n", scalar(keys %{ $show_scan{$p} });
    } else {
        # --- CIFS directory scan fallback ---
        my $m_path = get_scan_directory($p, 'movies');
        my $s_path = get_scan_directory($p, 'shows');

        print "Scanning " . ucfirst($p) . " Movies ($m_path)...\n";
        $movie_scan{$p} = scan_library($m_path, 1);
        printf "  Found %d movie titles\n", scalar(keys %{ $movie_scan{$p} });

        print "Scanning " . ucfirst($p) . " Shows ($s_path)...\n";
        $show_scan{$p} = scan_library($s_path, 0);
        printf "  Found %d TV show titles\n", scalar(keys %{ $show_scan{$p} });
    }
}
print "\n";

# Safety check: ensure Tim's "Workouts" items are not included in shows comparison
if (exists $show_scan{tim}) {
    for my $k (keys %{ $show_scan{tim} }) {
        if (($show_scan{tim}{$k}{display} // '') =~ /workout/i) {
            delete $show_scan{tim}{$k};
        }
    }
}

# Step 3: Compare
print "--- Step 3: Comparing Presence / Absence Across Four Locations ---\n";
my $movie_comparison = build_comparison('movies', \%movie_scan);
my $show_comparison  = build_comparison('shows',  \%show_scan);
warn_duplicate_titles(['movies', $movie_comparison], ['TV shows', $show_comparison]);

print sprintf("  Total Unique Movies:   %d\n", scalar(@$movie_comparison));
print sprintf("  Total Unique TV Shows: %d\n", scalar(@$show_comparison));
print "\n";

# Step 4: Export to CSV
print "--- Step 4: Saving Local CSV Reports ---\n";
my $movies_csv = File::Spec->catfile($OUTPUT_DIR, 'comparison_movies.csv');
my $shows_csv  = File::Spec->catfile($OUTPUT_DIR, 'comparison_tv_shows.csv');

export_csv($movies_csv, $movie_comparison, \@COLUMNS_MOVIES);
export_csv($shows_csv,  $show_comparison,  \@COLUMNS_SHOWS);
print "\n";

# Step 5: Upload to Google Sheets
print "--- Step 5: Exporting to Google Sheets ---\n";
upload_to_sheets('movies', $movie_comparison, \@COLUMNS_MOVIES);
upload_to_sheets('shows',  $show_comparison,  \@COLUMNS_SHOWS);
copy_csvs_to_data_vm();
print "\n";

# Step 6: Unmount CIFS shares (skipped for anyone using Plex API)
unless ($keep_mounted || $skip_mount) {
    my @needs_unmount = grep { !has_plex($_) } @PEOPLE;
    if (@needs_unmount) {
        print "--- Step 6: Cleaning up Mounts ---\n";
        for my $p (@needs_unmount) {
            unmount_share("$p-movies");
            unmount_share("$p-shows");
        }
        print "\n";
    }
}

print "Completed successfully!\n";

# Save updated release dates cache if we fetched new dates
if ($dates_cache_dirty) {
    print "Saving updated release dates cache ($DATES_FILE)...\n";
    eval {
        open(my $fh, '>:encoding(UTF-8)', $DATES_FILE) or die "Cannot write $DATES_FILE: $!";
        print $fh encode_json(\%movie_dates);
        close($fh);
        printf "  Saved %d entries\n", scalar keys %movie_dates;
    };
    warn "  [ERROR] Failed to save release dates cache: $@\n" if $@;
}

if ($watch_cache_dirty) {
    print "Saving updated watch options cache ($WATCH_CACHE_FILE)...\n";
    eval {
        open(my $fh, '>:encoding(UTF-8)', $WATCH_CACHE_FILE) or die "Cannot write $WATCH_CACHE_FILE: $!";
        print $fh encode_json(\%watch_cache);
        close($fh);
        printf "  Saved %d entries\n", scalar keys %watch_cache;
    };
    warn "  [ERROR] Failed to save watch options cache: $@\n" if $@;
}

if ($show_dates_dirty) {
    print "Saving updated TV episode dates cache ($SHOW_DATES_FILE)...\n";
    eval {
        open(my $fh, '>:encoding(UTF-8)', $SHOW_DATES_FILE) or die "Cannot write $SHOW_DATES_FILE: $!";
        print $fh encode_json(\%show_dates);
        close($fh);
        printf "  Saved %d entries\n", scalar keys %show_dates;
    };
    warn "  [ERROR] Failed to save TV episode dates cache: $@\n" if $@;
}
