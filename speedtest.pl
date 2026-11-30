#!/usr/bin/env perl
use strict;
use warnings;
use Time::HiRes   qw(gettimeofday tv_interval);
use POSIX         qw(strftime);

# ─────────────────────────────────────────────────────────────────────────────
#  speedtest.pl  –  Parallel Speed Test via curl + HTTP/2 + HTTPS
#  Uses Cloudflare's speed.cloudflare.com endpoint
#  Graded for Spectrum Internet Ultra (500/20 Mbps)
#
#  v3 changes vs v2 (raw Perl sockets):
#   • Delegates transfers to curl, gaining HTTP/2, TLS, and kernel-level I/O
#   • HTTP/2 multiplexing eliminates per-connection TCP ramp-up overhead
#   • HTTPS matches what browsers / Ookla actually test
#   • curl --write-out gives precise per-stream byte + timing stats
#   • Auto-detects HTTP/2 support and falls back to HTTP/1.1 gracefully
# ─────────────────────────────────────────────────────────────────────────────

my $HOST         = 'speed.cloudflare.com';
my $PARALLEL     = 8;      # simultaneous streams; raise to 16 on very fast links
my $PLAN_NAME    = 'Spectrum Internet Ultra';
my $PLAN_DL_MBPS = 500;
my $PLAN_UL_MBPS = 20;

# ── detect curl + HTTP/2 support ──────────────────────────────────────────────
my $HTTP2_FLAG;
{
    my $ver = `curl --version 2>/dev/null`;
    $HTTP2_FLAG = ($ver =~ /HTTP2|nghttp2/i) ? '--http2' : '';
}

# Download configs: [label, bytes_per_stream, url]
my @DL_CONFIGS = (
    ['25 MB x 8 streams',  25_000_000, "https://$HOST/__down?bytes=25000000"],
    ['50 MB x 8 streams',  50_000_000, "https://$HOST/__down?bytes=50000000"],
);

# Upload configs: [label, bytes_per_stream]
my @UL_CONFIGS = (
    ['2 MB x 8 streams',   2_000_000],
    ['5 MB x 8 streams',   5_000_000],
);

# ── helpers ───────────────────────────────────────────────────────────────────
sub hr  { print "-" x 64, "\n" }
sub hr2 { print "=" x 64, "\n" }

sub bytes_to_mbps {
    my ($bytes, $sec) = @_;
    return 0 if $sec <= 0;
    return ($bytes * 8) / $sec / 1_000_000;
}
sub format_mbps { sprintf("%.2f Mbps", shift) }

# ── grading ───────────────────────────────────────────────────────────────────
sub grade_speed {
    my ($measured, $target) = @_;
    my $pct = ($measured / $target) * 100;
    my ($letter, $label);
    if    ($pct >= 90) { $letter = 'A'; $label = 'Excellent' }
    elsif ($pct >= 75) { $letter = 'B'; $label = 'Good'      }
    elsif ($pct >= 50) { $letter = 'C'; $label = 'Fair'      }
    elsif ($pct >= 25) { $letter = 'D'; $label = 'Poor'      }
    else               { $letter = 'F'; $label = 'Very Poor'  }
    return ($letter, $label, $pct);
}

sub grade_latency {
    my ($ms) = @_;
    if    ($ms <  20) { return ('A', 'Excellent') }
    elsif ($ms <  50) { return ('B', 'Good')      }
    elsif ($ms < 100) { return ('C', 'Fair')      }
    elsif ($ms < 200) { return ('D', 'Poor')      }
    else              { return ('F', 'Very Poor')  }
}

# ── latency test (curl TTFB) ──────────────────────────────────────────────────
sub test_latency {
    my $proto = $HTTP2_FLAG ? 'HTTP/2' : 'HTTP/1.1';
    print "\n[LATENCY]  curl TTFB to $HOST via HTTPS/$proto  (10 pings)\n";
    hr();

    my @rtts;
    for my $i (1..10) {
        # time_starttransfer = TTFB in seconds (TCP+TLS+server response time)
        my @cmd = ('curl', ($HTTP2_FLAG ? $HTTP2_FLAG : ()),
                   '-s', '--max-time', '10',
                   '-o', '/dev/null',
                   '-w', '%{time_starttransfer}',
                   "https://$HOST/");
        my $out = '';
        open(my $cfh, '-|', @cmd) or next;
        $out = <$cfh>;
        close $cfh;

        my $rtt = ($out + 0) * 1000;   # seconds -> ms
        next unless $rtt > 0;
        push @rtts, $rtt;
        printf "  ping %-2d  ->  %.1f ms\n", $i, $rtt;
    }

    if (@rtts) {
        my $avg = do { my $s = 0; $s += $_ for @rtts; $s / @rtts };
        my $min = (sort { $a <=> $b } @rtts)[0];
        my $max = (sort { $b <=> $a } @rtts)[0];
        my $jitter = 0;
        $jitter += abs($_ - $avg) for @rtts;
        $jitter /= scalar @rtts;
        my ($grade, $label) = grade_latency($avg);
        hr();
        printf "  min=%.1fms  avg=%.1fms  max=%.1fms  jitter=%.1fms\n",
            $min, $avg, $max, $jitter;
        printf "  Grade: %s  (%s)\n", $grade, $label;
        return ($avg, $jitter);
    }
    return (undef, undef);
}

# ── parallel download (curl workers) ─────────────────────────────────────────
#
# Each child runs curl and writes "%{size_download} %{time_total}" back to
# the parent via a pipe. Wall-clock time across all children = true throughput.

sub _dl_worker {
    my ($wfh, $url) = @_;
    my @cmd = ('curl',
               ($HTTP2_FLAG ? $HTTP2_FLAG : ()),
               '-s', '-o', '/dev/null',
               '--write-out', '%{size_download} %{time_total}',
               $url);
    open(my $cfh, '-|', @cmd) or do { print $wfh "0 0\n"; return; };
    my $result = <$cfh>;
    close $cfh;
    print $wfh defined($result) ? "$result\n" : "0 0\n";
}

sub run_parallel_download {
    my ($label, $bytes_per_stream, $url) = @_;
    printf "  %-28s  ->  ", $label;

    my @pipes;
    my $wall_t0 = [gettimeofday];

    for my $i (1 .. $PARALLEL) {
        pipe(my $rfh, my $wfh) or die "pipe: $!";
        my $pid = fork();
        die "fork: $!" unless defined $pid;
        if ($pid == 0) {
            close $rfh;
            _dl_worker($wfh, $url);
            close $wfh;
            exit 0;
        }
        close $wfh;
        push @pipes, [$rfh, $pid];
    }

    my $total_bytes = 0;
    for my $p (@pipes) {
        my ($rfh, $pid) = @$p;
        my $line = <$rfh>;
        close $rfh;
        waitpid($pid, 0);
        $total_bytes += $1 if $line && $line =~ /^(\d+)\s+[\d.]+/;
    }

    my $wall_elapsed = tv_interval($wall_t0);
    my $mbps = bytes_to_mbps($total_bytes, $wall_elapsed);
    printf "%s  (%.2fs, %d MB total)\n",
        format_mbps($mbps), $wall_elapsed, int($total_bytes / 1_000_000);
    return $mbps;
}

sub test_download {
    my $proto = $HTTP2_FLAG ? 'HTTP/2' : 'HTTP/1.1';
    print "\n[DOWNLOAD]  $PARALLEL parallel curl streams ($proto + HTTPS)"
        . "  (Target: $PLAN_DL_MBPS Mbps)\n";
    hr();
    print "  Warming up (DNS cache + TLS session)...\n";

    # Warm-up: one small HTTPS fetch to prime DNS + TLS session cache
    system('curl', ($HTTP2_FLAG ? $HTTP2_FLAG : ()),
           '-s', '-o', '/dev/null', '--max-time', '10',
           "https://$HOST/__down?bytes=1000000");
    print "  Warm-up done. Starting parallel streams...\n\n";

    my @results;
    for my $entry (@DL_CONFIGS) {
        my ($label, $bytes, $url) = @$entry;
        my $mbps = run_parallel_download($label, $bytes, $url);
        push @results, $mbps if $mbps > 0;
    }

    my @valid = grep { $_ > 0 } @results;
    if (@valid) {
        my $avg  = do { my $s = 0; $s += $_ for @valid; $s / @valid };
        my $best = (sort { $b <=> $a } @valid)[0];
        my ($grade, $label, $pct) = grade_speed($best, $PLAN_DL_MBPS);
        hr();
        printf "  %-28s  ->  %s\n", "Average (parallel)", format_mbps($avg);
        printf "  %-28s  ->  %s  (%.0f%% of %d Mbps plan)\n",
            "Peak (parallel)", format_mbps($best), $pct, $PLAN_DL_MBPS;
        printf "  Grade: %s  (%s)\n", $grade, $label;
        return $best;
    }
    return undef;
}

# ── parallel upload (curl workers) ────────────────────────────────────────────

sub _ul_worker {
    my ($wfh, $tmpfile) = @_;
    my @cmd = ('curl',
               ($HTTP2_FLAG ? $HTTP2_FLAG : ()),
               '-s', '-o', '/dev/null',
               '-X', 'POST',
               '-H', 'Content-Type: application/octet-stream',
               '--data-binary', "\@$tmpfile",
               '--write-out', '%{size_upload} %{time_total}',
               "https://$HOST/__up");
    open(my $cfh, '-|', @cmd) or do { print $wfh "0 0\n"; return; };
    my $result = <$cfh>;
    close $cfh;
    print $wfh defined($result) ? "$result\n" : "0 0\n";
}

sub run_parallel_upload {
    my ($label, $bytes_per_stream) = @_;
    printf "  %-28s  ->  ", $label;

    # Write a single shared temp file; all children read it concurrently
    my $tmpfile = "/tmp/speedtest_ul_$$";
    open(my $fh, '>', $tmpfile) or die "Cannot create $tmpfile: $!";
    print $fh 'X' x $bytes_per_stream;
    close $fh;

    my @pipes;
    my $wall_t0 = [gettimeofday];

    for my $i (1 .. $PARALLEL) {
        pipe(my $rfh, my $wfh) or die "pipe: $!";
        my $pid = fork();
        die "fork: $!" unless defined $pid;
        if ($pid == 0) {
            close $rfh;
            _ul_worker($wfh, $tmpfile);
            close $wfh;
            exit 0;
        }
        close $wfh;
        push @pipes, [$rfh, $pid];
    }

    my $total_bytes = 0;
    for my $p (@pipes) {
        my ($rfh, $pid) = @$p;
        my $line = <$rfh>;
        close $rfh;
        waitpid($pid, 0);
        $total_bytes += $1 if $line && $line =~ /^(\d+)\s+[\d.]+/;
    }

    my $wall_elapsed = tv_interval($wall_t0);
    unlink $tmpfile;

    my $mbps = bytes_to_mbps($total_bytes, $wall_elapsed);
    printf "%s  (%.2fs, %d MB total)\n",
        format_mbps($mbps), $wall_elapsed, int($total_bytes / 1_000_000);
    return $mbps;
}

sub test_upload {
    my $proto = $HTTP2_FLAG ? 'HTTP/2' : 'HTTP/1.1';
    print "\n[UPLOAD]  $PARALLEL parallel curl streams ($proto + HTTPS)"
        . "  (Target: $PLAN_UL_MBPS Mbps)\n";
    hr();

    my @results;
    for my $entry (@UL_CONFIGS) {
        my ($label, $bytes) = @$entry;
        my $mbps = run_parallel_upload($label, $bytes);
        push @results, $mbps if $mbps > 0;
    }

    my @valid = grep { $_ > 0 } @results;
    if (@valid) {
        my $avg  = do { my $s = 0; $s += $_ for @valid; $s / @valid };
        my $best = (sort { $b <=> $a } @valid)[0];
        my ($grade, $label, $pct) = grade_speed($best, $PLAN_UL_MBPS);
        hr();
        printf "  %-28s  ->  %s\n", "Average (parallel)", format_mbps($avg);
        printf "  %-28s  ->  %s  (%.0f%% of %d Mbps plan)\n",
            "Peak (parallel)", format_mbps($best), $pct, $PLAN_UL_MBPS;
        printf "  Grade: %s  (%s)\n", $grade, $label;
        return $best;
    }
    return undef;
}

# ── report card ───────────────────────────────────────────────────────────────
sub print_report_card {
    my ($lat_avg, $jitter, $dl_best, $ul_best) = @_;
    my $proto = $HTTP2_FLAG ? 'HTTP/2' : 'HTTP/1.1';

    print "\n";
    hr2();
    print "  REPORT CARD  --  $PLAN_NAME\n";
    hr2();

    if (defined $lat_avg) {
        my ($g, $l) = grade_latency($lat_avg);
        printf "  Latency   :  %s  %-12s  (%.1f ms avg, %.1f ms jitter)\n",
            $g, "[$l]", $lat_avg, $jitter // 0;
    }
    if (defined $dl_best) {
        my ($g, $l, $pct) = grade_speed($dl_best, $PLAN_DL_MBPS);
        printf "  Download  :  %s  %-12s  (%.0f%% of %d Mbps -- %d streams %s)\n",
            $g, "[$l]", $pct, $PLAN_DL_MBPS, $PARALLEL, $proto;
    }
    if (defined $ul_best) {
        my ($g, $l, $pct) = grade_speed($ul_best, $PLAN_UL_MBPS);
        printf "  Upload    :  %s  %-12s  (%.0f%% of %d Mbps -- %d streams %s)\n",
            $g, "[$l]", $pct, $PLAN_UL_MBPS, $PARALLEL, $proto;
    }

    hr2();
    print "  Grading scale:\n";
    print "    A = 90-100%   Excellent\n";
    print "    B = 75-89%    Good\n";
    print "    C = 50-74%    Fair  (call Spectrum if consistent)\n";
    print "    D = 25-49%    Poor  (recommend calling Spectrum)\n";
    print "    F =  0-24%    Very Poor  (call Spectrum)\n";
    hr2();

    my @grades;
    push @grades, (grade_latency($lat_avg))[0]              if defined $lat_avg;
    push @grades, (grade_speed($dl_best, $PLAN_DL_MBPS))[0] if defined $dl_best;
    push @grades, (grade_speed($ul_best, $PLAN_UL_MBPS))[0] if defined $ul_best;

    my %rank = (A => 4, B => 3, C => 2, D => 1, F => 0);
    my $lowest = (sort { $rank{$a} <=> $rank{$b} } @grades)[0];

    print "\n  Recommendation: ";
    if    ($lowest eq 'A') { print "Your connection is performing great!\n" }
    elsif ($lowest eq 'B') { print "Your connection is healthy with minor headroom.\n" }
    elsif ($lowest eq 'C') { print "Speeds are below expectations. Try a wired\n"
                           . "    connection and retest. If still low, call Spectrum.\n" }
    elsif ($lowest eq 'D') { print "Significant speed issues detected. Check cables\n"
                           . "    and reboot your modem. Consider calling Spectrum.\n" }
    else                   { print "Severe speed issues. Reboot your modem and call\n"
                           . "    Spectrum at 1-833-267-6094.\n" }
    print "\n";
}

# ── main ──────────────────────────────────────────────────────────────────────
my $proto = $HTTP2_FLAG ? 'HTTP/2' : 'HTTP/1.1';

print "\n";
hr2();
printf "  Internet Speed Test  (Perl + curl -- %d parallel streams)\n", $PARALLEL;
printf "  Protocol : HTTPS + %s%s\n", $proto,
    ($HTTP2_FLAG ? '' : '  [upgrade curl for HTTP/2 support]');
printf "  Plan     : %s (%d/%d Mbps)\n", $PLAN_NAME, $PLAN_DL_MBPS, $PLAN_UL_MBPS;
print  "  Server   : speed.cloudflare.com\n";
printf "  Time     : %s\n", strftime("%Y-%m-%d %H:%M:%S", localtime);
hr2();

my ($lat, $jitter) = test_latency();
my $dl             = test_download();
my $ul             = test_upload();

print_report_card($lat, $jitter, $dl, $ul);
