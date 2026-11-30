#!/usr/bin/perl
use strict;
use warnings;
use File::Find;
use Getopt::Long;

# Configuration flags
my $delete = 0;
GetOptions("delete" => \$delete);

# The directory to search is the first non-option argument, or '.'
my $dir = shift @ARGV || '.';

unless (-d $dir) {
    die "Error: '$dir' is not a valid directory.\n";
}

print "Searching for empty directories in: $dir\n";
print "Mode: " . ($delete ? "DELETE" : "REPORT ONLY") . "\n";

# Using finddepth to handle nested empty directories bottom-up
finddepth(sub {
    # Only process directories
    if (-d $_ && $_ ne '.') {
        opendir(my $dh, $_) or return;
        my @files = grep { $_ ne '.' && $_ ne '..' } readdir($dh);
        closedir($dh);
        
        if (@files == 0) {
            if ($delete) {
                print "Removing: $File::Find::name\n";
                rmdir($_) or warn "Could not remove $File::Find::name: $!\n";
            } else {
                print "Found empty directory: $File::Find::name\n";
            }
        }
    }
}, $dir);
