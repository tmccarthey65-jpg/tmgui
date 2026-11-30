#!/usr/bin/perl

use strict;
use warnings;
use File::Basename qw(basename dirname);
use File::Spec;
use File::Path qw(make_path remove_tree);
use File::Copy::Recursive qw(dircopy);
use JSON::PP qw(decode_json);
use LWP::Simple qw(get);
use Getopt::Long;

$| = 1;  # Disable output buffering

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
my $dry_run = 0;
GetOptions("dry-run|n" => \$dry_run);

my $base_dir = '/Volumes/docker/Plex/Shows/RecordedTV';

# Load api_key from botfile.conf (sits next to this script).
my $api_key = load_api_key();
die "Could not read api_key from botfile.conf next to this script.\n"
    unless $api_key && length $api_key;

die "Base directory not found: $base_dir\n" unless -d $base_dir;

# ---------------------------------------------------------------------------
# Pre-fetch TMDB genre map  (id -> name)
# ---------------------------------------------------------------------------
my %genre_map = build_genre_map('tv');
warn "Warning: could not fetch TMDB TV genre list; genres may fall back to 'Other'.\n"
    unless %genre_map;

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
print "=" x 72 . "\n";
print " Mixer.pl  --  TV Show Genre Organizer\n";
print " Base : $base_dir\n";
print " Mode : " . ($dry_run ? "DRY RUN (nothing will be moved)" : "LIVE") . "\n";
print "=" x 72 . "\n\n";

my @show_dirs;
opendir(my $dh, $base_dir) or die "Cannot open $base_dir: $!\n";
my @entries = sort grep { $_ ne '.' && $_ ne '..' } readdir($dh);
closedir($dh);

# First gather all show folders, including those inside genre folders
for my $entry (@entries) {
    my $path = File::Spec->catdir($base_dir, $entry);
    next unless -d $path;

    my $has_tmdb_tag = ($entry =~ /\{tmdb-\d+\}/);
    my $has_year_tag = ($entry =~ /\(\d{4}\)/);

    if (!$has_tmdb_tag && !$has_year_tag && looks_like_genre_folder($path)) {
        opendir(my $subdh, $path) or next;
        my @subentries = sort grep { $_ ne '.' && $_ ne '..' } readdir($subdh);
        closedir($subdh);
        for my $subentry (@subentries) {
            my $subpath = File::Spec->catdir($path, $subentry);
            next unless -d $subpath;
            push @show_dirs, { name => $subentry, path => $subpath, parent_genre => $path };
        }
    } else {
        push @show_dirs, { name => $entry, path => $path, parent_genre => '' };
    }
}

my ($moved, $skipped, $failed) = (0, 0, 0);

for my $show (@show_dirs) {
    my $entry = $show->{name};
    my $path = $show->{path};

    # ------------------------------------------------------------------
    # Format single-digit Season folders with a leading zero
    # ------------------------------------------------------------------
    if (-d $path) {
        opendir(my $sdh, $path);
        if ($sdh) {
            my @season_dirs = grep { /^Season\s+\d$/i } readdir($sdh);
            closedir($sdh);
            for my $sub (@season_dirs) {
                if ($sub =~ /^Season\s+(\d)$/i) {
                    my $old_sub = File::Spec->catdir($path, $sub);
                    my $new_sub_name = sprintf("Season %02d", $1);
                    my $new_sub = File::Spec->catdir($path, $new_sub_name);
                    
                    if (-d $new_sub && lc($old_sub) ne lc($new_sub)) {
                        warn "  [WARN] Cannot format $sub to $new_sub_name as it already exists.\n";
                    } else {
                        unless ($dry_run) {
                            rename($old_sub, $new_sub) or warn "Failed to rename $old_sub to $new_sub: $!\n";
                        }
                        printf "  [FORMAT] %-58s  -> %s\n", "$entry/$sub", $new_sub_name;
                    }
                }
            }
        }
    }

    # ------------------------------------------------------------------
    # Determine show name, year, and TMDB ID from the folder name.
    # ------------------------------------------------------------------
    my ($show_name, $show_year, $tmdb_id) = parse_folder_name($entry);

    # ------------------------------------------------------------------
    # Resolve genre and year -- prefer direct ID lookup, fall back to search.
    # ------------------------------------------------------------------
    my $genre = '';
    my $fetched_year = '';
    my $fetched_id = '';

    if ($tmdb_id) {
        ($genre, $fetched_year) = get_genre_and_year_by_tmdb_id($tmdb_id);
        $fetched_id = $tmdb_id;
    }

    if (!$genre && $show_name) {
        ($genre, $fetched_year, $fetched_id) = get_genre_year_id_by_search($show_name, $show_year);
    }

    $genre = sanitize_filename($genre || 'Other');

    # ------------------------------------------------------------------
    # Build destination folder name, adding year if it was missing.
    # ------------------------------------------------------------------
    my $dest_entry = $entry;
    if (!$show_year && $fetched_year) {
        $tmdb_id ||= $fetched_id;
        $dest_entry = sprintf("%s (%s)", $show_name, $fetched_year);
        if ($tmdb_id) {
            $dest_entry .= " {tmdb-$tmdb_id}";
        }
    }

    # ------------------------------------------------------------------
    # Build destination path and move.
    # ------------------------------------------------------------------
    my $dest_path = File::Spec->catdir($base_dir, $dest_entry);

    if ($path eq $dest_path) {
        printf "  [SKIP] %-60s  (already correct)\n", $entry;
        $skipped++;
        next;
    }

    if (-d $dest_path) {
        printf "  [SKIP] %-60s  (destination already exists)\n", $entry;
        $skipped++;
        next;
    }

    if ($entry eq $dest_entry) {
        printf "  [MOVE] %-60s  -> Base/\n", $entry;
    } else {
        printf "  [RENAME] %-58s  -> Base/%s\n", $entry, $dest_entry;
    }

    unless ($dry_run) {
        # rename() is instant on the same filesystem.
        if (rename($path, $dest_path)) {
            $moved++;
        } else {
            # Cross-filesystem fallback: copy recursively, then delete source.
            print "         (rename failed, falling back to copy+delete)\n";
            my $ok = eval {
                dircopy($path, $dest_path)
                    or die "dircopy returned false: $!";
                remove_tree($path, { error => \my $errs });
                die join(', ', map { (values %$_)[0] } @$errs) if @$errs;
                1;
            };
            if ($ok) {
                $moved++;
            } else {
                warn "  [FAIL] $entry: $@\n";
                # Remove a partial destination copy to leave things clean.
                remove_tree($dest_path) if -d $dest_path;
                $failed++;
            }
        }
    } else {
        $moved++;   # "would move" counter for dry-run summary
    }
}

# ---------------------------------------------------------------------------
# Clean up empty genre folders
# ---------------------------------------------------------------------------
my %seen_genre_folders;
for my $show (@show_dirs) {
    if ($show->{parent_genre}) {
        $seen_genre_folders{$show->{parent_genre}} = 1;
    }
}

unless ($dry_run) {
    for my $gdir (keys %seen_genre_folders) {
        if (-d $gdir) {
            # rmdir only removes empty directories
            if (rmdir($gdir)) {
                printf "  [CLEANUP] Removed empty folder: %s\n", basename($gdir);
            }
        }
    }
}

print "\n" . "=" x 72 . "\n";
printf " %s: %d  |  Skipped: %d  |  Failed: %d\n",
    ($dry_run ? "Would move" : "Moved"), $moved, $skipped, $failed;
print "=" x 72 . "\n";

# ===========================================================================
# Subroutines
# ===========================================================================

# Parse a Plex-style show folder name into (show_name, year, tmdb_id).
# Handles: "Show Title (2020) {tmdb-12345}"
#          "Show Title (2020)"
#          "Show Title"
sub parse_folder_name {
    my ($name) = @_;

    my $tmdb_id = '';
    if ($name =~ /\{tmdb-(\d+)\}/) {
        $tmdb_id = $1;
        (my $tmp = $name) =~ s/\s*\{tmdb-\d+\}//g;
        $name = $tmp;
    }

    my ($show_name, $show_year) = ($name, '');
    if ($name =~ /^(.*?)\s*\((\d{4})\)\s*$/) {
        $show_name = $1;
        $show_year = $2;
    }
    $show_name =~ s/\s+$//;

    return ($show_name, $show_year, $tmdb_id);
}

# Return true if $path looks like an existing genre folder (i.e. its
# immediate children are themselves show folders with years / tmdb IDs).
sub looks_like_genre_folder {
    my ($path) = @_;
    return 0 unless -d $path;
    opendir(my $dh, $path) or return 0;
    my @children = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
    closedir($dh);
    return 0 unless @children;
    my $show_like = grep { /\(\d{4}\)/ || /\{tmdb-\d+\}/ } @children;
    # Treat as a genre folder when the majority of children look like shows.
    return ($show_like / scalar(@children)) >= 0.5;
}

# Hit the TMDB /tv/{id} endpoint and return the primary genre name and first air year.
sub get_genre_and_year_by_tmdb_id {
    my ($id) = @_;
    my $url  = "https://api.themoviedb.org/3/tv/$id?api_key=$api_key";
    my $json = get($url) or return ('', '');
    my $data = eval { decode_json($json) };
    return ('', '') unless $data && ref $data eq 'HASH';
    my $year = '';
    if ($data->{first_air_date} && $data->{first_air_date} =~ /^(\d{4})/) {
        $year = $1;
    }
    my $genres = $data->{genres};
    my $genre_name = (ref $genres eq 'ARRAY' && @$genres) ? $genres->[0]{name} : '';
    return ($genre_name, $year);
}

# Search TMDB for the show title (with optional year) and return the primary
# genre name, first air year, and tmdb id using the pre-fetched %genre_map.
sub get_genre_year_id_by_search {
    my ($name, $year) = @_;
    my $escaped = uri_escape($name);
    my $url = "https://api.themoviedb.org/3/search/tv"
            . "?api_key=$api_key&query=$escaped";
    $url .= "&first_air_date_year=$year" if $year;
    my $json = get($url) or return ('', '', '');
    my $data = eval { decode_json($json) };
    return ('', '', '') unless $data && ref $data eq 'HASH';
    my $results = $data->{results};
    return ('', '', '') unless ref $results eq 'ARRAY' && @$results;
    my $first = $results->[0];
    my $fetched_year = '';
    if ($first->{first_air_date} && $first->{first_air_date} =~ /^(\d{4})/) {
        $fetched_year = $1;
    }
    my $tmdb_id = $first->{id} // '';
    my $ids = $first->{genre_ids};
    my $genre_name = (ref $ids eq 'ARRAY' && @$ids) ? ($genre_map{ $ids->[0] } // '') : '';
    return ($genre_name, $fetched_year, $tmdb_id);
}

# Fetch the TMDB genre list for the given media type and return
# a hash of { id => name }.
sub build_genre_map {
    my ($media_type) = @_;
    my $url  = "https://api.themoviedb.org/3/genre/$media_type/list?api_key=$api_key";
    my $json = get($url) or return ();
    my $data = eval { decode_json($json) };
    return () unless $data && ref $data eq 'HASH' && ref $data->{genres} eq 'ARRAY';
    return map { $_->{id} => $_->{name} } @{ $data->{genres} };
}

# Read api_key from botfile.conf (same directory as this script).
sub load_api_key {
    my $conf = File::Spec->catfile(
        dirname(File::Spec->rel2abs($0)), 'botfile.conf'
    );
    open(my $fh, '<', $conf) or return '';
    while (my $line = <$fh>) {
        $line =~ s/#.*$//;
        next unless $line =~ /^\s*api_key\s*=\s*(.+?)\s*$/;
        close($fh);
        return $1;
    }
    close($fh);
    return '';
}

# Strip characters that are illegal or awkward in folder names.
sub sanitize_filename {
    my ($s) = @_;
    $s //= 'Other';
    $s =~ s{[/\\:*?"<>|]}{ }g;
    $s =~ s/\s+/ /g;
    $s =~ s/^\s+|\s+$//g;
    return length($s) ? $s : 'Other';
}

# Percent-encode a string for use in a URL query parameter.
sub uri_escape {
    my ($str) = @_;
    $str =~ s/([^A-Za-z0-9\-_.~])/sprintf("%%%02X", ord($1))/ge;
    return $str;
}
