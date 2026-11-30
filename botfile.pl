#!/usr/bin/perl
use strict;
use warnings;

# Ensure Perl library search path includes local Perl 5.42 module installs (TMDB, Params::Validate)
use lib qw(
    /usr/local/lib64/perl5/5.42
    /usr/local/share/perl5/5.42
);

use TMDB;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Find qw(find);
use File::Basename qw(basename dirname);
use File::Spec;
use JSON::PP qw(decode_json);
use LWP::Simple qw(get getstore is_success);
use Getopt::Long qw(GetOptions);

# --- Command Line Options ---------------------------------------------------
my ($cli_dry_run, $cli_yes, $cli_input, $cli_output, $cli_tv_output,
    $cli_genre_folders, $cli_copy_subs, $cli_help);

GetOptions(
    'dry-run|n'        => \$cli_dry_run,
    'yes|y'            => \$cli_yes,
    'input|i=s'        => \$cli_input,
    'output|o=s'       => \$cli_output,
    'tv-output=s'      => \$cli_tv_output,
    'genre-folders!'   => \$cli_genre_folders,
    'subtitles!'       => \$cli_copy_subs,
    'help|h'           => \$cli_help,
) or die "Error in command line arguments. Run with --help for usage.\n";

if ($cli_help) {
    print_usage();
    exit 0;
}

# --- Configuration ---------------------------------------------------------
# Settings are resolved in this order (first non-empty wins):
#   1. command-line flags (--dry-run, --yes, --input, --output, etc.)
#   2. environment variables: BOTFILE_API_KEY, BOTFILE_INPUT_DIR,
#      BOTFILE_OUTPUT_DIR, BOTFILE_TV_OUTPUT_DIR
#   3. botfile.conf sitting next to this script ("key = value" lines)
#   4. the built-in defaults in load_config()
my %cfg = load_config();

# Apply command line overrides
$cfg{dry_run}             = 1 if $cli_dry_run;
$cfg{auto_accept}         = 1 if $cli_yes;
$cfg{input_dir}           = $cli_input if defined $cli_input && length $cli_input;
$cfg{output_dir}          = $cli_output if defined $cli_output && length $cli_output;
$cfg{tv_output_dir}       = $cli_tv_output if defined $cli_tv_output && length $cli_tv_output;
$cfg{movie_genre_folders} = $cli_genre_folders if defined $cli_genre_folders;
$cfg{copy_subtitles}      = $cli_copy_subs if defined $cli_copy_subs;

my $api_key       = $cfg{api_key};
my $input_dir     = $cfg{input_dir};
my $output_dir    = $cfg{output_dir};       # Movies library root
my $tv_output_dir = $cfg{tv_output_dir};    # TV episodes library root

for my $k (qw(api_key input_dir output_dir tv_output_dir)) {
    die "Config error: '$k' is not set (edit botfile.conf next to this script).\n"
        unless defined $cfg{$k} && length $cfg{$k};
}
die "Input directory not found: $input_dir\n" unless -d $input_dir;

# Safety: when the libraries live on NAS mounts, refuse to run if a mount is
# missing -- otherwise matched files would silently pile up on the local disk.
if ($cfg{require_nas_mount}) {
    assert_on_nas_mount($output_dir);
    assert_on_nas_mount($tv_output_dir);
}

# Exclusions / copy history. The excludes file holds one entry per line:
#   - patterns (exact names or globs) for files/dirs to always skip, and
#   - full source paths of files already copied (appended automatically), so
#     re-runs never re-copy the same source ("historic copies").
my $excludes_file = $cfg{excludes_file};
my %exclude_exact;      # full entry strings (e.g. FileBot's NAS-side paths)
my %exclude_base;       # basenames of entries -- matches across machines/mounts
my @exclude_glob;       # compiled regexes for glob patterns (* ?)

# Once the user accepts a TV show match the first time, all later episodes of
# the same show (same TMDB ID) are copied automatically without prompting.
my %accepted_shows;     # tmdb_id => 1
load_excludes($excludes_file);

# Initialize TMDB
my $tmdb = eval { TMDB->new(apikey => $api_key) };
die "Failed to initialize TMDB API: $@\n" if $@ || !$tmdb;

# Pre-fetch genre ID -> name maps (one request each for movies and TV).
my %movie_genres = build_genre_map('movie');
my %tv_genres    = build_genre_map('tv');

# Track current active partial file copy for atomic cleanup on SIGINT
my $current_copy_part = undef;
$SIG{INT} = $SIG{TERM} = sub {
    my $sig = shift;
    if ($current_copy_part && -e $current_copy_part) {
        print "\n[Interrupted by $sig] Removing incomplete partial file: $current_copy_part\n";
        unlink $current_copy_part;
    }
    exit 1;
};

# Cache season episode titles: "$tv_id:$season" => { ep_num => ep_title }
my %season_cache;

print "Starting recursive scan of: $input_dir\n";
print "  Mode: DRY RUN (no files will be copied)\n" if $cfg{dry_run};
print "  Mode: AUTO-ACCEPT (--yes)\n" if $cfg{auto_accept};

# Recursively walk the input directory tree
find(
    {
        wanted   => \&process_file,
        no_chdir => 1,
    },
    $input_dir
);

# --- Run famCompare.pl (Y/N) -----------------------------------------------
{
    my $run_compare;
    if ($cfg{auto_accept}) {
        $run_compare = 1;
    } else {
        while (1) {
            print "\nRun Family Media Comparison (famCompare.pl)? [Y/N]: ";
            my $ans = <STDIN>;
            last unless defined $ans;   # EOF -- skip
            chomp $ans;
            $ans = uc($ans);
            if ($ans eq 'Y' || $ans eq '') {
                $run_compare = 1;
                last;
            }
            elsif ($ans eq 'N') {
                $run_compare = 0;
                last;
            }
            print "  Please enter Y or N.\n";
        }
    }

    if ($run_compare) {
        my $fam_script = File::Spec->catfile(dirname(File::Spec->rel2abs($0)), 'famCompare.pl');
        $fam_script = '/home/timmccarthey/Public/famCompare.pl' unless -f $fam_script;
        if (-f $fam_script) {
            print "Running Family Media Comparison ($fam_script)...\n";
            # chdir to /tmp before launching so the child process does not
            # inherit a CWD that sits on a mounted share -- that would hold
            # the filesystem busy and block umount inside famCompare.pl.
            my $saved_cwd = do { use Cwd qw(getcwd); getcwd() };
            chdir('/tmp');
            system('perl', $fam_script);
            chdir($saved_cwd) if defined $saved_cwd;
            if ($? == 0) {
                print "famCompare.pl completed successfully.\n";
            } else {
                warn "famCompare.pl exited with error (code " . ($? >> 8) . ").\n";
            }
        } else {
            warn "famCompare.pl not found at: $fam_script (skipped)\n";
        }
    } else {
        print "Skipping Family Media Comparison.\n";
    }
}

sub process_file {
    my $path     = $File::Find::name;   # full path to the current entry
    my $filename = basename($path);     # basename only (no_chdir sets $_ to full path)

    # Don't descend into excluded or metadata directories (Synology @eaDir, .git, etc.)
    if (-d $path) {
        if ($filename =~ /^\./ || $filename eq '@eaDir' || $filename eq '#recycle' || is_excluded($path)) {
            $File::Find::prune = 1;
        }
        return;
    }

    return if ($filename =~ /^\./);
    return unless -f $path;
    return unless $filename =~ /\.(mkv|avi|mp4|mov)$/i;

    if (is_excluded($path)) {
        print "Skipping (excluded): $path\n";
        return;
    }

    print "\n--- Processing: $path ---\n";

    # Preserve the original file extension for the copied file
    my ($ext) = $filename =~ /\.([^.]+)$/;

    # Route TV episodes and movies down separate paths.
    if (my $tv = parse_tv($filename)) {
        process_tv($path, $ext, $tv);
    } else {
        process_movie($path, $ext, $filename);
    }
}

# Handle a single movie file: search TMDB movies and copy into a Plex
# movie folder.
sub process_movie {
    my ($path, $ext, $filename) = @_;

    # 1. Clean the filename into a search query
    my ($search_query, $search_year) = clean_query($filename);

    unless (length $search_query) {
        print "Skipping: could not derive a title from '$filename'\n";
        return;
    }

    # Collect candidate years: from filename + current year range for retries
    my @candidate_years = collect_candidate_years($filename, $search_year);

    my $try_title = $search_query;
    my $try_year  = $search_year;
    my $attempt   = 0;

    MOVIE_RETRY: while (1) {
        $attempt++;
        print "Movie search: '$try_title' (Year: " . ($try_year || 'any') . ")\n";

        # 2. Query TMDB, preferring a year-constrained search but falling
        #    back to an unconstrained one when nothing comes back.
        my @results;
        my $search = eval { $tmdb->search() };
        if ($search) {
            if ($try_year) {
                @results = eval { $search->movie($try_title, { year => $try_year }) };
            }
            @results = eval { $search->movie($try_title) } unless @results;
        }
        if ($@) {
            warn "TMDB API query error: $@\n";
        }

        # 3. Pick the best result rather than blindly taking the first.
        my $m = pick_best_match(\@results, $try_title, $try_year);

        unless ($m) {
            print "No match found for: '$try_title' (year: " . ($try_year || 'any') . ")\n";
            my $action = prompt_no_match($try_title, \@candidate_years, \$try_year, \$try_title);
            last MOVIE_RETRY if $action eq 'skip';
            next  MOVIE_RETRY if $action eq 'retry';
            last  MOVIE_RETRY;   # shouldn't reach here
        }

        my $title = $m->{title};
        my $id    = $m->{id};
        my $year  = (defined $m->{release_date} && $m->{release_date} =~ /^(\d{4})/) ? $1 : "0000";

        # Supplement candidate years with years from top TMDB results
        push_result_years(\@candidate_years, \@results, 'release_date');

        print "Match Found: $title ($year) [TMDB ID: $id]\n";

        # 4. Confirm with the user
        my $action;
        if ($cfg{auto_accept}) {
            print "  Auto-accepting (--yes enabled).\n";
            $action = 'ok';
        } else {
            $action = confirm_match("$title ($year)", \@candidate_years, \$try_year, \$try_title);
        }

        if ($action eq 'skip') {
            print "Skipping: $filename\n";
            last MOVIE_RETRY;
        }
        elsif ($action eq 'retry') {
            next MOVIE_RETRY;
        }

        # User confirmed -- copy the file
        my $safe_title  = sanitize_filename($title);
        my $folder_name = "$safe_title ($year) {tmdb-$id}";
        
        my $genre       = $cfg{movie_genre_folders}
                        ? get_genre_name($m->{genre_ids}, \%movie_genres)
                        : "";
        my $target_dir  = length($genre)
                        ? "$output_dir/$genre/$folder_name"
                        : "$output_dir/$folder_name";

        make_path($target_dir) unless -d $target_dir || $cfg{dry_run};

        my $dest_file = "$target_dir/$safe_title.$ext";
        print "Copying to: $dest_file\n";

        if (safe_copy($path, $dest_file)) {
            print "Success.\n";
            record_processed($path);   # remember this source so we never re-copy it
            copy_companion_subtitles($path, $dest_file);
            # Download Artwork
            if (my $poster = $m->{poster_path}) {
                download_poster($poster, "$target_dir/folder.jpg");
            }
        }
        last MOVIE_RETRY;
    }
}

# --- Helpers ---------------------------------------------------------------

# Turn a raw video filename into a clean (title, year) search query.
sub clean_query {
    my ($filename) = @_;

    (my $name = $filename) =~ s/\.[^.]+$//;   # drop extension
    $name =~ s/[._]+/ /g;                      # dots/underscores -> spaces
    $name =~ s/\bx\s*26([45])\b/x26$1/gi;      # rejoin x 264 -> x264 after split

    # Extract the year (use the LAST valid release year token; release junk follows it).
    my $search_year = "";
    my @years = $name =~ /\b((?:19|20)\d{2})\b/g;
    if (@years) {
        my $current_year = (localtime)[5] + 1900;
        for my $y (reverse @years) {
            if ($y >= 1888 && $y <= $current_year + 1) {
                $search_year = $y;
                last;
            }
        }
        $search_year = $years[-1] unless length $search_year;

        # Strip from the LAST occurrence of $search_year, provided something remains
        if ($name =~ /^(.*)\b\Q$search_year\E\b(.*)$/) {
            my $prefix = $1;
            my $test_prefix = $prefix;
            $test_prefix =~ s/^\s+|\s+$//g;
            if (length $test_prefix) {
                $name = $prefix;
            }
        }
    }

    # Drop bracketed groups like [YTS.MX], (2020), {edition}.
    $name =~ s/[\[\({][^\]\)}]*[\]\)}]//g;

    # Strip common release / quality / codec / group tags anywhere.
    my @junk = qw(
        2160p 1080p 1080i 720p 576p 480p 4k uhd hdr hdr10 hdr10plus dv dolby vision
        webrip web-dl webdl web bluray blu-ray brrip bdrip dvdrip hdtv hdrip cam ts r5
        x264 x265 h264 h265 hevc avc av1 xvid divx 10bit 8bit
        aac ac3 eac3 dts dtshd dts-hd ddp5 ddp dd5 dd truehd atmos flac mp3 opus 5 1 7
        remux proper repack extended unrated uncut remastered remaster criterion
        directors director's cut theatrical imax multi dual subbed dubbed sub
        vostfr subita ita spa ger fra
        yify yts rarbg evo fgt ettv galaxyrg tgx rartv eztv
    );
    my $junk_re = join '|', map { quotemeta } @junk;
    $name =~ s/\b(?:$junk_re)\b//gi;

    # Trailing "-GROUP" release-group suffix. Require the token to be
    # all-uppercase/digits so real hyphenated titles (e.g. "Spider-Verse")
    # are preserved.
    $name =~ s/\s*-\s*[A-Z0-9]{2,}\s*$//;

    # Collapse leftover separators, stray bracket chars, and whitespace.
    $name =~ s/[\[\]\(\)\{\}]//g;
    $name =~ s/[-–—]+/ /g;
    $name =~ s/\s+/ /g;
    $name =~ s/^\s+|\s+$//g;

    # If $name became completely empty, fall back to $search_year
    if (!length($name) && length($search_year)) {
        $name = $search_year;
    }

    return ($name, $search_year);
}

# Normalize a title for comparison: lowercase, alphanumerics only.
sub norm_title {
    my ($t) = @_;
    $t = lc($t // "");
    $t =~ s/&/ and /g;
    $t =~ s/[^a-z0-9]+//g;
    return $t;
}

# Score candidate results and return the best one (or undef).
# $title_key/$date_key let the same scorer handle movies (title/release_date)
# and TV shows (name/first_air_date).
sub pick_best_match {
    my ($results, $query, $year, $title_key, $date_key) = @_;
    return undef unless $results && @$results;
    $title_key ||= 'title';
    $date_key  ||= 'release_date';

    my $nq = norm_title($query);

    my ($best, $best_score);
    for my $i (0 .. $#$results) {
        my $m  = $results->[$i];
        my $nt = norm_title($m->{$title_key});
        my $ry = (defined $m->{$date_key} && $m->{$date_key} =~ /^(\d{4})/) ? $1 : "";

        my $score = 0;
        $score += 100 if $nt eq $nq;                              # exact title
        $score += 40  if $nt ne $nq && ($nt =~ /\Q$nq\E/ || $nq =~ /\Q$nt\E/); # substring
        if ($year && $ry) {
            $score += 50 if $ry eq $year;                        # same year
            $score += 15 if abs($ry - $year) == 1;               # off-by-one
        }
        $score += 10 - $i if $i < 10;                            # TMDB relevance order

        if (!defined $best_score || $score > $best_score) {
            $best_score = $score;
            $best       = $m;
        }
    }
    return $best;
}

# Strip characters that are illegal/awkward in filenames.
sub sanitize_filename {
    my ($s) = @_;
    $s //= "";
    $s =~ s{[/\\:*?"<>|]}{ }g;   # illegal on common filesystems
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return $s;
}

# Detect a TV episode from a filename. Returns a hashref
# { show, year, season, episodes => [..] } or undef for non-TV files.
sub parse_tv {
    my ($filename) = @_;

    (my $name = $filename) =~ s/\.[^.]+$//;   # drop extension
    $name =~ s/[._]+/ /g;                      # dots/underscores -> spaces

    my ($season, @eps, $before);

    # SxxExx, with optional multi-episode runs: S01E01E02, S01E01-E02, or S01E01-03
    # Note: additional episodes must be E-prefixed or dash-prefixed numbers only;
    # bare \b would match resolution digits like "108" in "1080p" (e.g. S03E03.1080p).
    if ($name =~ /\bS(\d{1,2})[ ._-]?E(\d{1,3})((?:[ ._-]?(?:E\d{1,3}|-\d{1,3}))*)/i) {
        $season      = $1 + 0;
        my $first_ep = $2 + 0;
        $before      = substr($name, 0, $-[0]);
        push @eps, $first_ep;
        my $rest     = $3 // "";

        # Check for range notation: S01E01-03 or S01E01-E03
        if ($rest =~ /^[ ._-]?-?(\d{1,3})$/i) {
            my $end_ep = $1 + 0;
            if ($end_ep > $first_ep && ($end_ep - $first_ep) <= 12) {
                for my $e (($first_ep + 1) .. $end_ep) {
                    push @eps, $e;
                }
            } else {
                push @eps, $end_ep;
            }
        } else {
            while ($rest =~ /E(\d{1,3})/gi) {
                my $e = $1 + 0;
                push @eps, $e unless grep { $_ == $e } @eps;
            }
        }
    }
    # 1x02 / 01x02 style.
    elsif ($name =~ /\b(\d{1,2})x(\d{1,3})\b/i) {
        $season = $1 + 0;
        $before = substr($name, 0, $-[0]);
        push @eps, $2 + 0;
    }
    else {
        return undef;
    }

    my ($show, $year) = clean_query($before);
    return undef unless length $show;

    return {
        show     => $show,
        year     => $year,
        season   => $season,
        episodes => \@eps,
    };
}

# Fetch episode titles using season-level caching to minimize TMDB API calls.
sub fetch_episode_title {
    my ($tv_id, $season, $episode) = @_;
    my $key = "$tv_id:$season";
    if (!exists $season_cache{$key}) {
        my $url = "https://api.themoviedb.org/3/tv/$tv_id/season/$season?api_key=$api_key";
        my $json = eval { get($url) };
        if ($json) {
            my $data = eval { decode_json($json) };
            if ($data && ref $data eq 'HASH' && ref $data->{episodes} eq 'ARRAY') {
                my %eps;
                for my $ep (@{ $data->{episodes} }) {
                    if (defined $ep->{episode_number} && defined $ep->{name}) {
                        $eps{$ep->{episode_number}} = $ep->{name};
                    }
                }
                $season_cache{$key} = \%eps;
            } else {
                $season_cache{$key} = {};
            }
        } else {
            $season_cache{$key} = {};
        }
    }
    return $season_cache{$key}{$episode} // "";
}

# Handle a single TV episode file: search TMDB TV, then copy into a Plex
# "Show (Year) {tmdb-ID}/Season NN/Show (Year) - sNNeMM - Title.ext" layout.
sub process_tv {
    my ($path, $ext, $tv) = @_;

    my $show    = $tv->{show};
    my $ep_list = join ",", map { sprintf("E%02d", $_) } @{ $tv->{episodes} };

    # Collect candidate years from the original filename for retries
    my $orig_filename = basename($path);
    my @candidate_years = collect_candidate_years($orig_filename, $tv->{year});

    my $try_title = $show;
    my $try_year  = $tv->{year};

    TV_RETRY: while (1) {
        printf "TV search: '%s' (Year: %s) S%02d %s\n",
            $try_title, ($try_year || 'any'), $tv->{season}, $ep_list;

        my @results;
        my $search = eval { $tmdb->search() };
        if ($search) {
            if ($try_year) {
                @results = eval { $search->tv($try_title, { first_air_date_year => $try_year }) };
            }
            @results = eval { $search->tv($try_title) } unless @results;
        }
        if ($@) {
            warn "TMDB API query error: $@\n";
        }

        my $m = pick_best_match(\@results, $try_title, $try_year, 'name', 'first_air_date');
        unless ($m) {
            print "No TV match found for: '$try_title' (year: " . ($try_year || 'any') . ")\n";
            my $action = prompt_no_match($try_title, \@candidate_years, \$try_year, \$try_title);
            last TV_RETRY if $action eq 'skip';
            next  TV_RETRY if $action eq 'retry';
            last  TV_RETRY;
        }

        my $title = $m->{name} // $m->{original_name};
        my $id    = $m->{id};
        my $year  = (defined $m->{first_air_date} && $m->{first_air_date} =~ /^(\d{4})/)
                  ? $1 : "0000";

        # Supplement candidate years with years from top TMDB results
        push_result_years(\@candidate_years, \@results, 'first_air_date');

        print "Match Found: $title ($year) [TMDB ID: $id]\n";

        # Confirm with the user -- unless this show was already accepted earlier
        # in this run, in which case all subsequent episodes are auto-accepted.
        my $action;
        if ($accepted_shows{$id} || $cfg{auto_accept}) {
            if ($accepted_shows{$id}) {
                print "  Auto-accepting (show previously confirmed this run).\n";
            } else {
                print "  Auto-accepting (--yes enabled).\n";
            }
            $action = 'ok';
        } else {
            $action = confirm_match("$title ($year)", \@candidate_years, \$try_year, \$try_title);
        }

        if ($action eq 'skip') {
            print "Skipping: $orig_filename\n";
            last TV_RETRY;
        }
        elsif ($action eq 'retry') {
            next TV_RETRY;
        }

        # User confirmed -- copy the file
        my $safe_title  = sanitize_filename($title);
        my $show_folder = "$safe_title ($year) {tmdb-$id}";
        my $season_str  = sprintf("%02d", $tv->{season});
        my $season_dir  = "$tv_output_dir/$show_folder/Season $season_str";

        make_path($season_dir) unless -d $season_dir || $cfg{dry_run};

        # Episode code: S01E02 (single) or S01E02-E03 (multi-episode file).
        my $ep_code = "S$season_str" . "E"
            . join("-E", map { sprintf("%02d", $_) } @{ $tv->{episodes} });

        # Best-effort episode title (only meaningful for single-episode files).
        my $ep_suffix = "";
        if (@{ $tv->{episodes} } == 1) {
            my $ep_name = fetch_episode_title($id, $tv->{season}, $tv->{episodes}[0]);
            $ep_suffix = " - " . sanitize_filename($ep_name) if length $ep_name;
        }

        my $dest_file = "$season_dir/$safe_title - $ep_code$ep_suffix.$ext";
        print "Copying to: $dest_file\n";

        if (safe_copy($path, $dest_file)) {
            print "Success.\n";
            record_processed($path);   # remember this source so we never re-copy it
            copy_companion_subtitles($path, $dest_file);
            $accepted_shows{$id} = 1;  # auto-accept remaining episodes of this show
            # Show poster (once per show folder).
            my $poster_dest = "$tv_output_dir/$show_folder/folder.jpg";
            if (my $poster = $m->{poster_path}) {
                download_poster($poster, $poster_dest);
            }
        }
        last TV_RETRY;
    }
}

# --- Atomic copy & Subtitle handling ---------------------------------------

# Safe file copy: writes to a temporary .part file and atomically renames.
# Checks existing destination files to prevent unnecessary transfers.
sub safe_copy {
    my ($src, $dest) = @_;

    if ($cfg{dry_run}) {
        print "  [DRY RUN] Would copy: $src -> $dest\n";
        return 1;
    }

    if (-e $dest) {
        my $src_size  = -s $src  // 0;
        my $dest_size = -s $dest // 0;
        if ($src_size > 0 && $src_size == $dest_size) {
            print "  Notice: Destination already exists with identical size ($dest_size bytes). Skipping re-copy.\n";
            return 1;
        } else {
            print "  Warning: Destination already exists ($dest_size bytes vs src $src_size bytes). Overwriting...\n";
        }
    }

    my $part = "$dest.part";
    $current_copy_part = $part;
    unlink $part if -e $part;

    if (!copy($src, $part)) {
        warn "  Copy failed: $!\n";
        unlink $part if -e $part;
        $current_copy_part = undef;
        return 0;
    }

    if (!rename($part, $dest)) {
        warn "  Failed to rename $part to $dest: $!\n";
        unlink $part if -e $part;
        $current_copy_part = undef;
        return 0;
    }

    $current_copy_part = undef;
    return 1;
}

# Automatically copy companion subtitles (.srt, .vtt, etc.) matching the video.
sub copy_companion_subtitles {
    my ($src_video_path, $dest_video_path) = @_;
    return unless $cfg{copy_subtitles};

    my $src_dir  = dirname($src_video_path);
    my $src_file = basename($src_video_path);
    (my $src_stem = $src_file) =~ s/\.[^.]+$//;

    my $dest_dir  = dirname($dest_video_path);
    my $dest_file = basename($dest_video_path);
    (my $dest_stem = $dest_file) =~ s/\.[^.]+$//;

    opendir(my $dh, $src_dir) or return;
    my @files = readdir($dh);
    closedir($dh);

    for my $f (@files) {
        next if $f =~ /^\./;
        if ($f =~ /^(\Q$src_stem\E)(.*)\.(srt|vtt|sub|idx)$/i) {
            my $extra_tags = $2 // "";
            my $sub_ext    = lc($3);
            my $src_sub    = "$src_dir/$f";
            next unless -f $src_sub;

            my $dest_sub = "$dest_dir/$dest_stem$extra_tags.$sub_ext";
            print "  Copying companion subtitle: $f -> " . basename($dest_sub) . "\n";
            safe_copy($src_sub, $dest_sub);
        }
    }
}

# Download poster image safely with HTTP status and content validation.
sub download_poster {
    my ($poster_path, $dest_file) = @_;
    return unless $poster_path;

    if ($cfg{dry_run}) {
        print "  [DRY RUN] Would download poster to: $dest_file\n";
        return;
    }
    return if -e $dest_file && -s $dest_file > 0;

    my $url = "https://image.tmdb.org/t/p/original" . $poster_path;
    my $tmp = "$dest_file.tmp";
    my $rc  = getstore($url, $tmp);

    if (is_success($rc) && -s $tmp > 0) {
        rename $tmp, $dest_file;
    } else {
        unlink $tmp if -e $tmp;
        warn "  Notice: Failed to download poster ($url, status: $rc)\n" unless is_success($rc);
    }
}

# --- Interactive confirmation helpers -------------------------------------

# After a TMDB match is found, ask the user to confirm, retry with a different
# year or title, or skip the file entirely.
# Returns: 'ok' | 'retry' | 'skip'
# Side-effect on 'retry': updates $$year_ref and/or $$title_ref.
sub confirm_match {
    my ($label, $candidate_years, $year_ref, $title_ref) = @_;

    while (1) {
        print "\n  Proposed match: $label\n";
        print "  [Y] Accept and copy\n";
        print "  [N] Reject -- retry with a different year\n";
        print "  [T] Edit search title\n" if defined $title_ref;
        print "  [S] Skip this file\n";
        print "  Choice [" . (defined $title_ref ? "Y/N/T/S" : "Y/N/S") . "]: ";
        my $ans = <STDIN>;
        return 'skip' unless defined $ans;   # EOF
        chomp $ans;
        $ans = uc($ans);

        return 'ok'   if $ans eq 'Y' || $ans eq '';
        return 'skip' if $ans eq 'S';

        if ($ans eq 'T' && defined $title_ref) {
            print "  Enter new search title: ";
            my $new_t = <STDIN>;
            return 'skip' unless defined $new_t;
            chomp $new_t;
            $new_t =~ s/^\s+|\s+$//g;
            if (length $new_t) {
                $$title_ref = $new_t;
                return 'retry';
            }
            print "  Title cannot be empty.\n";
            next;
        }

        if ($ans eq 'N') {
            return prompt_no_match($label, $candidate_years, $year_ref, $title_ref);
        }
        print "  Invalid choice.\n";
    }
}

# Called when the user rejects a match OR when no match was found.
# Presents a numbered list of options (candidate years, title edit, custom year, skip).
sub prompt_no_match {
    my ($context, $candidate_years, $year_ref, $title_ref) = @_;

    # De-duplicate and sort descending (most recent first)
    my @years = do {
        my %seen;
        grep { !$seen{$_}++ } sort { $b <=> $a } @$candidate_years;
    };

    print "\n  Retry search for: $context\n";
    print "  Choose an option:\n";

    my $idx = 1;
    my @menu;
    for my $y (@years) {
        printf "    [%d] Search with year %s\n", $idx, $y;
        push @menu, { type => 'year', val => $y };
        $idx++;
    }
    printf "    [%d] Any year (no year filter)\n", $idx;
    push @menu, { type => 'year', val => '' };
    $idx++;

    printf "    [%d] Enter a custom year\n", $idx;
    push @menu, { type => 'custom_year' };
    $idx++;

    if (defined $title_ref) {
        printf "    [%d] Edit search title\n", $idx;
        push @menu, { type => 'custom_title' };
        $idx++;
    }

    printf "    [%d] Skip this file\n", $idx;
    push @menu, { type => 'skip' };

    while (1) {
        print "  Choice [1-$idx]: ";
        my $ans = <STDIN>;
        return 'skip' unless defined $ans;   # EOF / Ctrl-D
        chomp $ans;
        next unless $ans =~ /^\d+$/;
        my $n = int($ans);

        if ($n >= 1 && $n <= $idx) {
            my $item = $menu[$n - 1];
            if ($item->{type} eq 'skip') {
                return 'skip';
            }
            elsif ($item->{type} eq 'custom_year') {
                print "  Enter year (4 digits): ";
                my $cy = <STDIN>;
                return 'skip' unless defined $cy;
                chomp $cy;
                if ($cy =~ /^(19|20)\d{2}$/) {
                    $$year_ref = $cy;
                    return 'retry';
                }
                print "  Invalid year. Please enter a 4-digit year (e.g. 2005).\n";
                next;
            }
            elsif ($item->{type} eq 'custom_title') {
                print "  Enter new search title: ";
                my $new_t = <STDIN>;
                return 'skip' unless defined $new_t;
                chomp $new_t;
                $new_t =~ s/^\s+|\s+$//g;
                if (length $new_t) {
                    $$title_ref = $new_t;
                    return 'retry';
                }
                print "  Title cannot be empty.\n";
                next;
            }
            elsif ($item->{type} eq 'year') {
                $$year_ref = $item->{val};
                return 'retry';
            }
        }
        print "  Invalid choice.\n";
    }
}

# Extract all plausible release years from a filename plus an already-known
# year hint.  Returns a de-duplicated list (order preserved).
sub collect_candidate_years {
    my ($filename, $known_year) = @_;
    my $current_year = (localtime)[5] + 1900;
    my @years;
    push @years, $known_year if $known_year && $known_year =~ /^\d{4}$/;
    my @found = $filename =~ /\b((19|20)\d{2})\b/g;
    for my $y (@found) {
        push @years, $y if $y >= 1888 && $y <= $current_year + 1;
    }
    my %seen;
    return grep { !$seen{$_}++ } @years;
}

# Pull air/release years from top-N TMDB result rows and add to the candidates
# list (in place).  $date_key is 'release_date' or 'first_air_date'.
sub push_result_years {
    my ($candidates, $results, $date_key) = @_;
    my %seen = map { $_ => 1 } @$candidates;
    my $current_year = (localtime)[5] + 1900;
    for my $r (@{$results}[0..4]) {   # top 5 results
        last unless defined $r;
        next unless defined $r->{$date_key} && $r->{$date_key} =~ /^(\d{4})/;
        my $y = $1;
        next unless $y >= 1888 && $y <= $current_year + 1;
        push @$candidates, $y unless $seen{$y}++;
    }
}

# --- Genre helpers --------------------------------------------------------

# Fetch the TMDB genre list for 'movie' or 'tv' and return a hash of
# { genre_id => genre_name }.  Falls back to an empty hash on any error.
sub build_genre_map {
    my ($media_type) = @_;   # 'movie' or 'tv'
    my $url  = "https://api.themoviedb.org/3/genre/$media_type/list?api_key=$api_key";
    my $json = eval { get($url) };
    unless ($json) {
        warn "Notice: Could not fetch TMDB $media_type genre list (HTTP request failed). Genre classification will fallback to 'Other'.\n";
        return ();
    }
    my $data = eval { decode_json($json) };
    return () unless $data && ref $data eq 'HASH' && ref $data->{genres} eq 'ARRAY';
    return map { $_->{id} => $_->{name} } @{ $data->{genres} };
}

# Given an arrayref of genre IDs and a genre-map hashref, return the name
# of the first/primary genre, or "Other" when none is available.
sub get_genre_name {
    my ($ids, $map) = @_;
    if ($ids && ref $ids eq 'ARRAY' && @$ids) {
        for my $id (@$ids) {
            my $name = $map->{$id};
            return sanitize_filename($name) if defined $name && length $name;
        }
    }
    return 'Other';
}

# --- Config / environment --------------------------------------------------

# Load settings from env vars, then botfile.conf, then built-in defaults.
sub load_config {
    my $script_dir = dirname(File::Spec->rel2abs($0));
    my %defaults = (
        api_key             => '',    # set in botfile.conf or $BOTFILE_API_KEY
        input_dir           => '/home/timmccarthey/Downloads/Local',
        output_dir          => '/home/timmccarthey/Documents',
        tv_output_dir       => '/home/timmccarthey/Documents/TV Shows',
        require_nas_mount   => 0,
        excludes_file       => '',    # empty = exclusions/history disabled
        movie_genre_folders => 1,
        copy_subtitles      => 1,
        dry_run             => 0,
        auto_accept         => 0,
    );

    # Locate botfile.conf next to this script, independent of the cwd.
    my $conf = "$script_dir/botfile.conf";
    my %file;
    if (open my $fh, '<', $conf) {
        while (my $line = <$fh>) {
            $line =~ s/#.*$//;                                  # strip comments
            next unless $line =~ /^\s*([A-Za-z_]\w*)\s*=\s*(.*?)\s*$/;
            my ($k, $v) = (lc $1, $2);
            $v =~ s/^["']|["']$//g;                             # optional quotes
            $file{$k} = $v;
        }
        close $fh;
    }

    my %env = (
        api_key            => $ENV{BOTFILE_API_KEY},
        input_dir          => $ENV{BOTFILE_INPUT_DIR},
        output_dir         => $ENV{BOTFILE_OUTPUT_DIR},
        tv_output_dir      => $ENV{BOTFILE_TV_OUTPUT_DIR},
        excludes_file      => $ENV{BOTFILE_EXCLUDES_FILE},
    );

    my %cfg;
    for my $k (keys %defaults) {
        $cfg{$k} = (defined $env{$k}  && length $env{$k})  ? $env{$k}
                 : (defined $file{$k} && length $file{$k}) ? $file{$k}
                 :                                           $defaults{$k};
    }
    $cfg{require_nas_mount} =
        ($cfg{require_nas_mount} && $cfg{require_nas_mount} !~ /^(0|no|false|off)$/i)
        ? 1 : 0;
    $cfg{movie_genre_folders} =
        ($cfg{movie_genre_folders} && $cfg{movie_genre_folders} !~ /^(0|no|false|off)$/i)
        ? 1 : 0;
    $cfg{copy_subtitles} =
        ($cfg{copy_subtitles} && $cfg{copy_subtitles} !~ /^(0|no|false|off)$/i)
        ? 1 : 0;

    return %cfg;
}

# Confirm $dir lives on a mounted filesystem (i.e. a different device than the
# local root "/"). Guards against the NAS share being unmounted, which would
# otherwise let files copy onto the local disk under an empty mount point.
sub assert_on_nas_mount {
    my ($dir) = @_;

    # The library leaf may not exist yet; walk up to the nearest ancestor
    # that does (that's the mount point itself).
    my $probe = $dir;
    while (!-e $probe) {
        my $parent = dirname($probe);
        last if $parent eq $probe;
        $probe = $parent;
    }

    my @root = stat('/');
    my @tgt  = stat($probe);
    if (@root && @tgt && $root[0] == $tgt[0]) {
        die <<"MSG";
Refusing to run: '$dir' is on the local disk, not a NAS mount.
The Synology share is probably not mounted. Mount it and try again, or set
'require_nas_mount = 0' in botfile.conf to allow sorting into local folders.
MSG
    }
}

# --- Exclusions / copy history ---------------------------------------------

# True if filename is too generic to exclude globally by basename
sub is_generic_basename {
    my ($name) = @_;
    return 1 if $name =~ /^(sample|preview|track\d*|cd\d*|disc\d*|part\d*|e?\d{1,3})\.(mkv|avi|mp4|mov)$/i;
    return 1 if length($name) <= 6;
    return 0;
}

# Read the excludes file into %exclude_exact (literal names/paths) and
# @exclude_glob (compiled regexes for entries containing * or ?). Missing
# file is fine -- it just means nothing is excluded yet.
sub load_excludes {
    my ($file) = @_;
    return unless defined $file && length $file;
    open my $fh, '<', $file or return;   # not yet created is OK
    my $n = 0;
    while (my $line = <$fh>) {
        $line =~ s/\r?\n$//;
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '' || $line =~ /^#/;      # blank / comment
        if ($line =~ /[*?]/) {
            push @exclude_glob, glob_to_regex($line);
        } else {
            $exclude_exact{$line} = 1;
            # Index the basename too, so a FileBot entry recorded as a
            # NAS-side path (/volume1/Torrent/foo.mkv) still matches the same
            # release seen locally (~/Downloads/foo.mkv), unless it is a generic name.
            my $base = basename($line);
            $exclude_base{$base} = 1 unless is_generic_basename($base);
        }
        $n++;
    }
    close $fh;
    print "Loaded $n exclusion(s) from $file\n" if $n;
}

# Convert a shell-style glob (only * and ? are special) into a case-
# insensitive anchored regex.
sub glob_to_regex {
    my ($glob) = @_;
    my $re = join '', map {
          $_ eq '*' ? '.*'
        : $_ eq '?' ? '.'
        :             quotemeta($_)
    } split //, $glob;
    return qr/^$re$/i;
}

# True if $path should be skipped: it (or its basename, or any directory
# component) is listed literally, or its basename/full path matches a glob.
sub is_excluded {
    my ($path) = @_;
    return 0 unless %exclude_exact || %exclude_base || @exclude_glob;

    my $base = basename($path);
    return 1 if $exclude_exact{$path} || $exclude_base{$base};

    # Any path segment listed literally (e.g. "Sample", "extras").
    for my $seg (grep { length } split m{/}, $path) {
        return 1 if $exclude_exact{$seg} || $exclude_base{$seg};
    }
    for my $re (@exclude_glob) {
        return 1 if $base =~ $re || $path =~ $re;
    }
    return 0;
}

# Append a successfully-copied source path to the excludes file so future
# runs skip it. Also updates the in-memory set for the current run.
sub record_processed {
    my ($path) = @_;
    return if $cfg{dry_run};

    my $base = basename($path);
    $exclude_exact{$path} = 1;
    $exclude_base{$base} = 1 unless is_generic_basename($base);
    return unless defined $excludes_file && length $excludes_file;
    if (open my $fh, '>>', $excludes_file) {
        print {$fh} "$path\n";
        close $fh;
    } else {
        warn "Could not update excludes file '$excludes_file': $!\n";
    }
}

# Print help/usage documentation.
sub print_usage {
    print <<"USAGE";
Usage: $0 [options]

Options:
  -n, --dry-run          Simulate matches and renaming without copying files or downloading posters
  -y, --yes              Auto-accept matches without interactive confirmation prompts
  -i, --input <dir>      Override input directory to scan
  -o, --output <dir>     Override movies output directory
  --tv-output <dir>      Override TV shows output directory
  --no-genre-folders     Disable movie primary-genre subfolders (sort directly into movie root)
  --no-subtitles         Disable copying companion subtitle files (.srt, .vtt, etc.)
  -h, --help             Show this help screen
USAGE
}
