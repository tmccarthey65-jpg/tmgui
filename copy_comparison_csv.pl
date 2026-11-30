#!/usr/bin/perl
#
# copy_comparison_csv.pl
#
# Copies ~/Public/comparison_*.csv to a remote host's ~/data directory and
# verifies every file with sha256.  Uses rsync when the remote has it and
# falls back to scp when it does not.
#
# Usage:
#   ./copy_comparison_csv.pl [-n] [-v] [-q] [--log FILE] [--delete]
#                            [--host user@host] [--dir data]
#                            [--src ~/Public] [--pattern 'comparison_*.csv']
#                            [--method auto|rsync|scp]
#
# Exit codes: 0 = success, 1 = error, 2 = usage, 3 = checksum mismatch

use strict;
use warnings;
use File::Basename qw(basename);
use File::Glob     qw(bsd_glob);
use Digest::SHA;
use Getopt::Long   qw(GetOptions);
use IPC::Open3     qw(open3);
use Symbol         qw(gensym);
use POSIX          qw(strftime);

my $REMOTE_HOST = $ENV{REMOTE_HOST} || 'timmccarthey@instance-20261129-135313';
my $REMOTE_DIR  = $ENV{REMOTE_DIR}  || 'data';
my $SRC_DIR     = $ENV{SRC_DIR}     || "$ENV{HOME}/Public";
my $PATTERN     = $ENV{CSV_PATTERN} || 'comparison_*.csv';
my $METHOD      = 'auto';
# Extra files shipped alongside the CSVs (space-separated, relative to SRC_DIR).
# media_tracker.cgi is the web viewer for the data; it is copied and verified
# with the CSVs, then chmod +x'd on the remote so it can be moved into cgi-bin.
my $COMPANION_FILES = $ENV{COMPANION_FILES} || 'media_tracker.cgi';

my @SSH_OPTS = qw(-o BatchMode=yes -o ConnectTimeout=10);

my ($dry_run, $verbose, $quiet, $help, $delete_extras, $logfile);
GetOptions(
    'dry-run|n'            => \$dry_run,
    'verbose|v'            => \$verbose,
    'quiet|q'              => \$quiet,
    'delete|delete-extraneous' => \$delete_extras,
    'log=s'                => \$logfile,
    'help|h'               => \$help,
    'host=s'               => \$REMOTE_HOST,
    'dir=s'                => \$REMOTE_DIR,
    'src=s'                => \$SRC_DIR,
    'pattern=s'            => \$PATTERN,
    'method=s'             => \$METHOD,
) or usage(2);

usage(0) if $help;
usage(2) unless $METHOD =~ /\A(auto|rsync|scp)\z/;
usage(2) unless defined $REMOTE_HOST and length $REMOTE_HOST;
$quiet = 0 if $verbose;          # -v wins over -q

my $LOG_FH;

eval { main(); 1 } or do {
    my $err = $@ || "unknown error\n";
    print STDERR $err;
    log_line("ERROR: $err", 1);
    exit 1;
};

# --------------------------------------------------------------------------
sub main {
    open_log();
    log_line("--- start: $SRC_DIR/$PATTERN -> $REMOTE_HOST:$REMOTE_DIR"
        . ($dry_run ? " (dry-run)" : ''), 1);

    # 1. Locate the source files -------------------------------------------
    my $glob = "$SRC_DIR/$PATTERN";
    my @csv = grep { -f $_ } bsd_glob($glob);
    die "no files matched $glob\n" unless @csv;

    # Companion files (e.g. the CGI viewer) travel with the data.
    my @companions = grep { -f $_ }
        map  { "$SRC_DIR/$_" }
        grep { length } split /\s+/, $COMPANION_FILES;
    my @files = (@csv, @companions);

    out(sprintf "source      : %s (%d file%s)\n", $glob, scalar @csv,
        @csv == 1 ? '' : 's');
    if (@companions) {
        out(sprintf "companion%s  : %s\n",
            @companions == 1 ? '' : 's',
            join ', ', map { basename($_) } @companions);
    }
    out(sprintf "destination : %s:%s\n\n", $REMOTE_HOST, $REMOTE_DIR);

    for my $f (@files) {
        die "cannot read $f\n" unless -r $f;
        out(sprintf "  %-40s %10s\n", basename($f), human(-s $f));
    }
    out("\n");

    # 2. Is the host reachable (key auth, no password prompt)? -------------
    my ($rc, $out, $err) = run('ssh', @SSH_OPTS, $REMOTE_HOST, 'true');
    if ($rc != 0) {
        my $msg = ($err =~ /Host key verification failed/)
            ? "host key not trusted yet; run: ssh $REMOTE_HOST hostname"
            : "ssh $REMOTE_HOST failed (exit $rc): " . first_line($err);
        die "$msg\n";
    }

    # 3. Resolve and create the remote directory ---------------------------
    ($rc, $out, $err) = run('ssh', @SSH_OPTS, $REMOTE_HOST, 'printf %s "$HOME"');
    die "cannot determine remote HOME: " . first_line($err) . "\n" if $rc != 0;
    my $home = strip($out);
    my $remote_dir = $REMOTE_DIR;
    $remote_dir =~ s{\A~/}{};
    $remote_dir = "$home/$remote_dir" unless $remote_dir =~ m{\A/};
    $remote_dir =~ s{/+\z}{};

    if ($dry_run) {
        out("[dry-run] would mkdir -p $remote_dir\n");
    } else {
        ($rc, $out, $err) = run('ssh', @SSH_OPTS, $REMOTE_HOST, "mkdir -p $remote_dir");
        die "mkdir -p $remote_dir failed: " . first_line($err) . "\n" if $rc != 0;
    }

    # 4. Pick a transport ---------------------------------------------------
    my $method = $METHOD;
    if ($method eq 'auto') {
        my ($has_rsync) = run('ssh', @SSH_OPTS, $REMOTE_HOST, 'command -v rsync');
        $method = ($has_rsync == 0) ? 'rsync' : 'scp';
        out("transport   : $method" . ($method eq 'scp' ? " (no rsync on remote)\n" : "\n"))
            if $verbose;
    } elsif ($method eq 'rsync') {
        my ($has_rsync) = run('ssh', @SSH_OPTS, $REMOTE_HOST, 'command -v rsync');
        die "rsync requested but not installed on $REMOTE_HOST\n" if $has_rsync != 0;
    }

    # 5. Transfer -----------------------------------------------------------
    my @quiet_opt = $quiet ? ('-q') : ();
    my @cmd = $method eq 'rsync'
        ? ('rsync', @quiet_opt, '-avz', '--info=progress2',
           '-e', 'ssh ' . join(' ', @SSH_OPTS),
           @files, "$REMOTE_HOST:$remote_dir/")
        : ('scp', @quiet_opt, @SSH_OPTS, @files, "$REMOTE_HOST:$remote_dir/");

    out("running     : @cmd\n\n") if $verbose or $dry_run;
    if ($dry_run) {
        out("[dry-run] transfer skipped\n[dry-run] verification skipped\n");
        prune_remote(\@files, $remote_dir) if $delete_extras;
        out("\n[dry-run] no changes made\n");
        return;
    }

    # stream transfer output straight to the terminal (unless quiet)
    if ($quiet) {
        my ($trc, $tout, $terr) = run(@cmd);
        die "transfer failed (exit $trc): " . first_line($terr) . "\n" if $trc != 0;
    } else {
        system(@cmd) == 0 or die "transfer failed (exit " . ($? >> 8) . ")\n";
    }

    # 6. Verify -------------------------------------------------------------
    my %local;
    $local{basename($_)} = sha256_file($_) for @files;

    my $list = join ' ', map { shq(basename($_)) } @files;
    ($rc, $out, $err) = run('ssh', @SSH_OPTS, $REMOTE_HOST,
        "cd " . shq($remote_dir) . " && sha256sum $list");
    die "remote sha256sum failed: " . first_line($err) . "\n" if $rc != 0;

    my %remote;
    for my $line (split /\n/, $out) {
        next unless $line =~ /\A([0-9a-f]{64})\s+\*?(\S+)\z/;
        $remote{$2} = $1;
    }

    my $bad = 0;
    out("\n" . '=' x 72 . "\n");
    out(sprintf "%-32s %10s  %s\n", 'file', 'size', 'sha256');
    for my $name (sort keys %local) {
        my $ok = (defined $remote{$name} && $remote{$name} eq $local{$name});
        $bad++ unless $ok;
        out(sprintf "%-32s %10s  %s %s\n", $name,
            human(-s "$SRC_DIR/$name"),
            substr($local{$name}, 0, 16) . '...',
            $ok ? 'OK' : 'MISMATCH');
    }
    out('=' x 72 . "\n");

    if ($bad) {
        note("FAILED: $bad file(s) did not match\n");
        exit 3;
    }

    # Make any transferred scripts executable on the remote side.
    for my $c (@companions) {
        my $name = basename($c);
        next unless $name =~ /\.(cgi|py|pl|sh)\z/;
        my ($crc) = run('ssh', @SSH_OPTS, $REMOTE_HOST,
            'chmod +x -- ' . shq("$remote_dir/$name"));
        note("WARNING: could not chmod +x $name\n") if $crc != 0;
    }

    # 7. Optionally remove remote files that no longer exist locally --------
    prune_remote(\@files, $remote_dir) if $delete_extras;

    note(sprintf "SUCCESS: %d file(s) copied to %s:%s and verified\n",
        scalar @files, $REMOTE_HOST, $remote_dir);
    return 0;
}

# Remove remote files matching $PATTERN that have no local counterpart.
sub prune_remote {
    my ($files, $remote_dir) = @_;

    my %keep = map { basename($_) => 1 } @$files;
    my $find = 'find ' . shq($remote_dir) . ' -maxdepth 1 -type f -name '
             . shq($PATTERN) . q{ -printf '%f\n'};
    my ($rc, $out, $err) = run('ssh', @SSH_OPTS, $REMOTE_HOST, $find);
    if ($rc != 0) {
        note("WARNING: could not list remote files for pruning: "
            . first_line($err) . "\n");
        return;
    }

    my @stale = grep { /\S/ && !$keep{$_} } map { strip($_) } split /\n/, $out;
    if (!@stale) {
        out("[prune] no extraneous remote files\n");
        return;
    }

    my $prefix = $dry_run ? '[dry-run] would remove' : '[prune] removing';
    for my $name (@stale) {
        next if $name =~ m{/} or $name eq '.' or $name eq '..';
        out("$prefix: $remote_dir/$name\n");
        next if $dry_run;
        my ($rrc, undef, $rerr) = run('ssh', @SSH_OPTS, $REMOTE_HOST,
            'rm -f -- ' . shq("$remote_dir/$name"));
        if ($rrc != 0) {
            note("WARNING: could not remove $name: " . first_line($rerr) . "\n");
            next;
        }
        log_line("removed $remote_dir/$name", 1);
    }
}

# --------------------------------------------------------------------------
sub run {
    my @cmd = @_;
    my $err_fh = gensym;
    my ($in, $out);
    my $pid = eval { open3($in, $out, $err_fh, @cmd) };
    if (!$pid) {
        my $e = $@ || $!;
        return (127, '', "cannot execute $cmd[0]: $e");
    }
    close $in;
    my $stdout = read_all($out);
    my $stderr = read_all($err_fh);
    waitpid($pid, 0);
    return ($? >> 8, $stdout, $stderr);
}

sub read_all {
    my $fh = shift;
    local $/;
    my $data = <$fh>;
    return defined $data ? $data : '';
}

sub sha256_file {
    my $file = shift;
    open(my $fh, '<:raw', $file) or die "open $file: $!";
    my $sha = Digest::SHA->new(256);
    $sha->addfile($fh);
    close $fh;
    return $sha->hexdigest;
}

sub shq {
    my $s = shift;
    $s = '' unless defined $s;
    $s =~ s/'/'\\''/g;
    return "'$s'";
}

sub strip      { my $s = shift; $s =~ s/\A\s+|\s+\z//g; return $s }
sub first_line { my $s = shift; my @l = grep { /\S/ } split /\n/, ($s // ''); return @l ? $l[0] : 'no output' }

sub human {
    my $n = shift;
    return '-' unless defined $n;
    my @u = qw(B K M G T);
    my $i = 0;
    while ($n >= 1024 && $i < $#u) { $n /= 1024; $i++ }
    return $i ? sprintf('%.0f%s', $n, $u[$i]) : "${n}B";
}

# ---- output plumbing -----------------------------------------------------
sub out {                      # normal chatter: suppressed by -q, always logged
    my $msg = shift;
    print $msg unless $quiet;
    log_line($msg, 1);
}

sub note {                     # important: always printed, always logged
    my $msg = shift;
    print $msg;
    log_line($msg, 1);
}

sub open_log {
    return unless defined $logfile and length $logfile;
    $logfile =~ s{\A~/}{$ENV{HOME}/};
    if (open($LOG_FH, '>>', $logfile)) {
        $LOG_FH->autoflush(1);
    } else {
        warn "cannot open log file $logfile: $!\n";
        undef $LOG_FH;
    }
}

sub log_line {
    my ($msg) = @_;
    return unless $LOG_FH;
    my $ts = strftime('%Y-%m-%d %H:%M:%S', localtime);
    for my $line (split /\n/, $msg) {
        next unless length $line;
        print $LOG_FH "$ts  $line\n";
    }
}

sub usage {
    my $code = shift // 0;
    my $fh   = $code ? \*STDERR : \*STDOUT;
    print $fh <<'USAGE';
copy_comparison_csv.pl - copy comparison_*.csv to a remote host and verify

    ./copy_comparison_csv.pl [options]

Options:
    -n, --dry-run        show the plan, transfer nothing
    -v, --verbose        echo the commands being run (overrides -q)
    -q, --quiet          only print warnings and the final summary
        --delete         remove remote files matching --pattern that have no
                         local counterpart (destructive; runs after verification)
        --log FILE       append timestamped log lines to FILE
        --host HOST      remote target (default: $REMOTE_HOST env or built-in)
        --dir DIR        remote directory (default: data, relative to remote $HOME)
        --src DIR        local source directory (default: ~/Public)
        --pattern GLOB   filename pattern (default: comparison_*.csv)
        --method M       auto | rsync | scp (default: auto)
    -h, --help           this message

Companion files: media_tracker.cgi is copied alongside the CSVs and made
executable on the remote (override with COMPANION_FILES).

Environment: REMOTE_HOST, REMOTE_DIR, SRC_DIR, CSV_PATTERN, COMPANION_FILES
Exit codes:  0 ok, 1 error, 2 usage, 3 checksum mismatch
USAGE
    exit $code;
}
