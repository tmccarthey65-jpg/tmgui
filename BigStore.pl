#!/usr/bin/perl

use strict;
use warnings;
use File::Find;
use File::Spec;
use File::Copy::Recursive qw(dircopy);
use Getopt::Long;
use HTTP::Tiny;

$| = 1; # Disable output buffering

# Configuration
my $is_shows = 0;
my $do_sync  = 0;
GetOptions(
    "s|shows" => \$is_shows,
    "sync"    => \$do_sync,
);

my $type_label = $is_shows ? "TV Shows" : "Movies";
my $list_file   = File::Spec->catfile($ENV{HOME}, 'Documents', 'List.txt');

# Optional sync from Google Sheets (Harp Wants)
if ($do_sync) {
    print "Syncing '$type_label' from Google Sheets (Harp Wants)...\n";
    my $sheet_url = 'https://docs.google.com/spreadsheets/d/1gtoeGqmI6u_UNjpHrNR28BCe_s16q9SgawOp61NMzj8/export?format=csv&gid=505168067';
    my $http = HTTP::Tiny->new(timeout => 15);
    my $resp = $http->get($sheet_url);
    if ($resp->{success}) {
        my @items;
        for my $line (split /\r?\n/, $resp->{content}) {
            my @fields = parse_csv_line($line);
            my $val = $is_shows ? $fields[2] : $fields[0];
            if (defined $val) {
                $val =~ s/^\s+|\s+$//g;
                next if $val eq '' || $val =~ /^neither of us have/i;
                push @items, $val;
            }
        }
        open(my $wfh, '>', $list_file) or die "Could not write to $list_file: $!\n";
        for my $item (@items) {
            print $wfh "$item\n";
        }
        close($wfh);
        print "Synced " . scalar(@items) . " items to $list_file\n";
    } else {
        die "Failed to sync from Google Sheets: $resp->{status} $resp->{reason}\n";
    }
}
my $csv_file    = $is_shows 
    ? File::Spec->catfile($ENV{HOME}, 'Public', 'plex_tv_shows.csv')
    : File::Spec->catfile($ENV{HOME}, 'Public', 'plex_movies.csv');
my $source_dir  = $is_shows
    ? File::Spec->catfile($ENV{HOME}, 'Public', 'TimShows')
    : File::Spec->catfile($ENV{HOME}, 'Public', 'TimMovies');
my $dest_parent = $is_shows
    ? '/run/media/timmccarthey/BIGSTORAGE/Shows'
    : '/run/media/timmccarthey/BIGSTORAGE/Movies';

# Check if source and destination exist
die "List file not found: $list_file\n" unless -e $list_file;
die "CSV file not found: $csv_file\n" unless -e $csv_file;
die "Source directory not found: $source_dir\n" unless -d $source_dir;
die "Destination directory not found: $dest_parent\n" unless -d $dest_parent;

# Verify that source directory is actually mounted
if (system('mountpoint', '-q', $source_dir) != 0) {
    my $mount_cmd = $is_shows ? '~/Public/tim-shows.pl mt' : '~/Public/tim-movies.pl mt';
    die "Source directory is not mounted: $source_dir\nPlease mount it first with:\n  $mount_cmd\n";
}

# Read CSV and build mapping (if Path is available)
my %plex_path_map;
print "Reading $csv_file and mapping to local mount $source_dir...\n";
open(my $cfh, '<', $csv_file) or die "Could not open CSV file: $!\n";
my $header = <$cfh>;
while (my $line = <$cfh>) {
    chomp $line;
    my @fields = parse_csv_line($line);
    
    # For Movies, Path is index 5. For TV Shows, there is no Path in the current CSV.
    if (!$is_shows && scalar @fields >= 6) {
        my $title = $fields[0];
        my $year  = $fields[1];
        my $path  = $fields[5];
        
        my $cleaned = clean_name($title);
        my $key = $cleaned . ($year || "");
        
        if ($path =~ m|/DVD/(.+)/[^/]+$|) {
            $plex_path_map{$key} = $1;
        }
    }
}
close($cfh);

# Read list of items to copy
my %items_to_find;
open(my $fh, '<', $list_file) or die "Could not open list file: $!\n";
while (my $line = <$fh>) {
    chomp $line;
    $line =~ s/^\s+|\s+$//g; # trim spaces
    next if $line eq '';
    
    my ($title, $year);
    if ($line =~ /^(.*?)\s*\((\d{4})\)$/) {
        $title = $1;
        $year  = $2;
    } else {
        $title = $line;
    }
    
    my $cleaned_title = clean_name($title);
    my $key = $cleaned_title . ($year || "");
    
    $items_to_find{$key} = {
        original => $line,
        title    => $title,
        year     => $year,
        cleaned  => $cleaned_title
    };
}
close($fh);

# Check disk space on destination
my $df_out = `df -BG "$dest_parent" | awk 'NR==2 {print \$4}'`;
if ($df_out) {
    $df_out =~ s/G//g;
    my $free_gb = int($df_out);
    print "Available space on BIGSTORAGE: ${free_gb}GB\n";
    if ($free_gb < 5) {
        die "Error: Less than 5GB available on BIGSTORAGE. Aborting.\n";
    }
}

print "Processing requested $type_label...\n";

# First, try to use the CSV map (only for Movies since TV CSV has no path)
if (keys %plex_path_map) {
    my @requested_keys = keys %items_to_find;
    foreach my $key (@requested_keys) {
        if (exists $plex_path_map{$key}) {
            my $rel_path = $plex_path_map{$key};
            my $source_path = File::Spec->catfile($source_dir, $rel_path);
            my @dirs = File::Spec->splitdir($rel_path);
            my $folder_name = $dirs[-1];
            my $dest_path = File::Spec->catfile($dest_parent, $folder_name);
            
            if (-d $source_path) {
                if (-d $dest_path) {
                    # print "Already exists: $folder_name\n";
                } else {
                    print "Found match via CSV: '$items_to_find{$key}->{original}'\n";
                    my $num_copied = dircopy($source_path, $dest_path);
                    if (defined $num_copied) {
                        print "  Success ($num_copied items copied)\n";
                    } else {
                        warn "  Failed to copy $folder_name: $!\n";
                    }
                }
                delete $items_to_find{$key};
            }
        }
    }
}

# Fallback: Recursive search
if (keys %items_to_find) {
    print "Searching recursively for remaining " . scalar(keys %items_to_find) . " $type_label...\n";
    
    # Pre-clean the titles for faster lookup
    my %cleaned_to_keys;
    foreach my $key (keys %items_to_find) {
        push @{$cleaned_to_keys{$items_to_find{$key}->{cleaned}}}, $key;
    }

    find({
        wanted => sub {
            my $folder_name = $_;
            return unless -d $File::Find::name;
            
            my $cleaned_folder = clean_name($folder_name);
            
            if (exists $cleaned_to_keys{$cleaned_folder}) {
                foreach my $key (@{$cleaned_to_keys{$cleaned_folder}}) {
                    next unless exists $items_to_find{$key}; # Might have been deleted in this loop
                    
                    my $info = $items_to_find{$key};
                    my $source_path = $File::Find::name;
                    my $dest_path   = File::Spec->catfile($dest_parent, $folder_name);
                    
                    if (-d $dest_path) {
                        # print "Already exists: $folder_name\n";
                        delete $items_to_find{$key};
                    } else {
                        print "Found match via search: '$info->{original}' -> folder '$folder_name'\n";
                        my $num_copied = dircopy($source_path, $dest_path);
                        if (defined $num_copied) {
                            print "  Success ($num_copied items copied)\n";
                            delete $items_to_find{$key};
                        } else {
                            warn "  Failed to copy $folder_name: $!\n";
                        }
                    }
                }
            }
        },
        no_chdir => 0,
    }, $source_dir);
}

if (keys %items_to_find) {
    print "\n$type_label not found (" . scalar(keys %items_to_find) . "):\n";
    foreach my $key (sort keys %items_to_find) {
        print "  - $items_to_find{$key}->{original}\n";
    }
}

sub clean_name {
    my $name = shift;
    return "" unless defined $name;
    $name = lc($name);
    $name =~ s/\((19|20)\d{2}\)//g; # Remove (YYYY)
    $name =~ s/\b(19|20)\d{2}\b//g; # Remove YYYY
    $name =~ s/\{tmdb-\d+\}//g;     # Remove {tmdb-ID}
    $name =~ s/[^a-z0-9]//g;        # Remove dots, spaces, special chars
    return $name;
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

print "Finished.\n";
