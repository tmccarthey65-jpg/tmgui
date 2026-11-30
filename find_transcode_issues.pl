#!/usr/bin/env perl
use strict;
use warnings;
use File::Find;
use JSON::PP;

# ─────────────────────────────────────────────────────────────────────────────
# find_atv_shield_transcodes.pl
# Optimized for Apple TV 4K & Nvidia Shield Pro clients.
# Ignores formats these clients handle natively and flags only true bottlenecks
# that force a NAS CPU transcode.
# ─────────────────────────────────────────────────────────────────────────────

my $dir = shift @ARGV;

unless ($dir && -d $dir) {
    die "Usage: $0 <directory_to_scan>\nExample: $0 /path/to/movies\n";
}

my $ffprobe_check = `which ffprobe 2>/dev/null`;
unless ($ffprobe_check) {
    die "Error: 'ffprobe' is not installed. Please install ffmpeg.\n";
}

print "Scanning directory for Apple TV / Shield bottlenecks: $dir\n";
print "=" x 60 . "\n\n";

my $issue_count = 0;

sub process_file {
    my $file = $_;
    my $path = $File::Find::name;

    return unless -f $file;
    return unless $file =~ /\.(mkv|mp4|avi|mov|m4v)$/i;

    my $escaped_path = $path;
    $escaped_path =~ s/"/\\"/g;
    
    my $cmd = qq(ffprobe -v quiet -print_format json -show_streams "$escaped_path");
    my $json_out = `$cmd`;
    return unless $json_out;

    my $data = eval { decode_json($json_out) };
    if ($@) {
        warn "Warning: Could not parse ffprobe output for $file\n";
        return;
    }

    my @bottlenecks;
    my $needs_video_transcode = 0;

    for my $stream (@{ $data->{streams} || [] }) {
        my $type  = $stream->{codec_type} || '';
        my $codec = lc($stream->{codec_name} || '');

        if ($type eq 'video') {
            next if $codec =~ /mjpeg|png|bmp|jpeg/; 
            
            # 1. 10-bit H.264 (Hi10P) - Strict check ensuring pixel format is actually 10-bit
            my $pix_fmt = lc($stream->{pix_fmt} || '');
            my $profile = lc($stream->{profile} || '');
            
            if ($codec eq 'h264' && ($pix_fmt =~ /10/ || $profile =~ /high 10/) && $pix_fmt !~ /yuv420p$/) {
                push @bottlenecks, "Hi10P 10-bit H.264 ($profile) forces CPU transcode on Apple TV/Shield";
                $needs_video_transcode = 1;
            }

            # 2. Legacy / Obsolete Video Codecs
            if ($codec =~ /vc1|mpeg2video|msmpeg4/) {
                push @bottlenecks, "Obsolete video codec ($codec) lacks modern hardware acceleration";
                $needs_video_transcode = 1;
            }
        }
    }

    if (@bottlenecks) {
        $issue_count++;
        print "[!] Bottleneck found for Apple TV/Shield: $path\n";
        for my $issue (@bottlenecks) {
            print "    - $issue\n";
        }
        
        print "\n    [Suggested fix command]:\n";
        
        # Unmanic Custom Video Options
        my $v_codec = $needs_video_transcode 
            ? "-c:v libx264 -preset slow -tune film -global_quality 23 -look_ahead 1 -pix_fmt yuv420p" 
            : "-c:v copy";
        
        my $out_file = $file;
        $out_file =~ s/\.[^.]+$/.fixed.mp4/;
        
        # Unmanic Custom Advanced Options (-strict -2 -max_muxing_queue_size 2048 -movflags +faststart)
        print "    ffmpeg -i \"$path\" -strict -2 -max_muxing_queue_size 2048 $v_codec -c:a copy -movflags +faststart \"/tmp/$out_file\"\n";
        print "-" x 60 . "\n";
    }
}

find(\&process_file, $dir);

if ($issue_count == 0) {
    print "Great news! No files found that will break direct play on your Apple TV or Shield.\n";
} else {
    print "\nScan complete. Found $issue_count file(s) requiring conversion for your clients.\n";
}
