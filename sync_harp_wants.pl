#!/usr/bin/env perl

use strict;
use warnings;
use HTTP::Tiny;
use File::Spec;
use Getopt::Long;

my $is_shows = 0;
my $dry_run  = 0;
my $custom_dest;

GetOptions(
    "s|shows"     => \$is_shows,
    "d|dry-run"   => \$dry_run,
    "o|output=s"  => \$custom_dest,
    "h|help"      => sub {
        print "Usage: $0 [options]\n";
        print "Options:\n";
        print "  -s, --shows        Sync TV Shows (Column C) instead of Movies (Column A)\n";
        print "  -d, --dry-run      Print titles found without writing to List.txt\n";
        print "  -o, --output FILE  Specify custom output file (default: ~/Documents/List.txt)\n";
        print "  -h, --help         Show this help message\n";
        exit 0;
    }
);

my $sheet_url  = 'https://docs.google.com/spreadsheets/d/1gtoeGqmI6u_UNjpHrNR28BCe_s16q9SgawOp61NMzj8/export?format=csv&gid=505168067';
my $list_file  = $custom_dest || File::Spec->catfile($ENV{HOME}, 'Documents', 'List.txt');
my $type_label = $is_shows ? "TV Shows" : "Movies";

print "Fetching 'Harp Wants' tab from Google Sheets...\n";

my $http = HTTP::Tiny->new(timeout => 15);
my $resp = $http->get($sheet_url);

die "Failed to fetch Google Sheet: $resp->{status} $resp->{reason}\n" unless $resp->{success};

my @items;
for my $line (split /\r?\n/, $resp->{content}) {
    my @fields = parse_csv_line($line);
    # Column A (index 0) = Movies
    # Column C (index 2) = TV Shows
    my $val = $is_shows ? $fields[2] : $fields[0];
    if (defined $val) {
        $val =~ s/^\s+|\s+$//g;
        next if $val eq '';
        next if $val =~ /^neither of us have/i;
        push @items, $val;
    }
}

print "Found " . scalar(@items) . " $type_label in 'Harp Wants'.\n";

if ($dry_run) {
    print "\nTitles:\n";
    for my $item (@items) {
        print "  - $item\n";
    }
    exit 0;
}

# Write to List.txt
open(my $fh, '>', $list_file) or die "Cannot write to $list_file: $!\n";
for my $item (@items) {
    print $fh "$item\n";
}
close($fh);

print "Successfully synced " . scalar(@items) . " $type_label to $list_file\n";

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
