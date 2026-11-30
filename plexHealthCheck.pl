#!/usr/bin/env perl

use strict;
use warnings;
use utf8;
use autodie;
use Getopt::Long qw(GetOptions);
use File::Slurp  qw(read_file);
use JSON         qw(decode_json encode_json);
use LWP::UserAgent;
use XML::Parser;
use POSIX        qw(strftime);

$| = 1;
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
my $SHARES_JSON_PATH = '/home/timmccarthey/Public/shares.json';
my $STATE_FILE       = '/home/timmccarthey/Public/plex_health_state.json';

# Optional Telegram config — set these to get alerts/reports sent to Telegram.
# Leave blank to disable Telegram and print to stdout only.
my $TELEGRAM_BOT_TOKEN = '';   # e.g. '123456789:AAFxxxxxxxxxxxxxxx'
my $TELEGRAM_CHAT_ID   = '';   # e.g. '-1001234567890' or your personal chat id

# Thresholds
my $WARN_DISK_PCT      = 85;   # warn if disk usage >= this percent
my $CRIT_DISK_PCT      = 95;   # critical if disk usage >= this percent
my $TIMEOUT_SECS       = 10;   # HTTP timeout per server

# ---------------------------------------------------------------------------
# CLI Flags
# ---------------------------------------------------------------------------
my $quiet     = 0;   # suppress stdout (useful when only sending Telegram)
my $telegram  = 0;   # force-send Telegram even if no problems
my $no_tg     = 0;   # suppress Telegram, print to stdout only
my $help      = 0;

GetOptions(
    'quiet'      => \$quiet,
    'telegram'   => \$telegram,
    'no-telegram'=> \$no_tg,
    'help|h'     => \$help,
) or die usage();

if ($help) { print usage(); exit 0; }

sub usage {
    return <<END;
Usage: $0 [options]

  --telegram      Always send a Telegram report (even if everything is OK)
  --no-telegram   Print to stdout only; suppress Telegram
  --quiet         Suppress stdout output (send Telegram only)
  --help          Show this help

Telegram is sent automatically on any WARN/CRIT condition, or when
--telegram is given. Set \$TELEGRAM_BOT_TOKEN and \$TELEGRAM_CHAT_ID
in the script to enable it.
END
}

# ---------------------------------------------------------------------------
# Load config
# ---------------------------------------------------------------------------
die "Error: $SHARES_JSON_PATH not found\n" unless -f $SHARES_JSON_PATH;
my $shares = decode_json(read_file($SHARES_JSON_PATH));

my %plex_cfg;
if (exists $shares->{plex}) {
    for my $person (keys %{ $shares->{plex} }) {
        my $cfg = $shares->{plex}{$person};
        $plex_cfg{$person} = { url => $cfg->{url}, token => $cfg->{token} }
            if $cfg->{url} && $cfg->{token};
    }
}
die "No Plex servers found in shares.json\n" unless %plex_cfg;

my $UA = LWP::UserAgent->new(timeout => $TIMEOUT_SECS);
$UA->requests_redirectable(['GET']);

# Canonical display order
my @PEOPLE = grep { exists $plex_cfg{$_} } qw(tim mike mom dennis);

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Fetch a Plex API endpoint; returns (decoded_content, undef) or (undef, error_string)
sub plex_get {
    my ($url) = @_;
    my $resp = eval { $UA->get($url) };
    return (undef, "HTTP error: $@") if $@;
    return (undef, $resp->status_line) unless $resp->is_success;
    return ($resp->decoded_content, undef);
}

# Parse a small XML blob; returns root element or undef on error
sub parse_xml {
    my ($xml, $label) = @_;
    my $root;
    my @stack;
    my $p = XML::Parser->new(
        Handlers => {
            Start => sub {
                my ($exp, $tag, %a) = @_;
                my $node = { _tag => $tag, _attrs => \%a, _children => [] };
                if (@stack) { push @{ $stack[-1]{_children} }, $node }
                else        { $root = $node }
                push @stack, $node;
            },
            End => sub { pop @stack },
        }
    );
    eval { $p->parse($xml) };
    return (undef, $@) if $@;
    return ($root, undef);
}

sub attrs { return %{ $_[0]{_attrs} } }

sub fmt_bytes {
    my ($b) = @_;
    return '?' unless defined $b && $b =~ /^\d+$/;
    my @units = qw(B KB MB GB TB);
    my $i = 0;
    while ($b >= 1024 && $i < $#units) { $b /= 1024; $i++ }
    return sprintf('%.1f %s', $b, $units[$i]);
}

sub fmt_duration {
    my ($ms) = @_;
    return '?' unless defined $ms && $ms =~ /^\d+$/;
    my $s = int($ms / 1000);
    my $h = int($s / 3600); $s %= 3600;
    my $m = int($s / 60);   $s %= 60;
    return $h ? sprintf('%dh%02dm', $h, $m) : sprintf('%dm%02ds', $m, $s);
}

sub age_str {
    my ($epoch) = @_;
    return 'never' unless $epoch && $epoch =~ /^\d+$/;
    my $ago = time() - $epoch;
    return $ago < 60        ? 'just now'
         : $ago < 3600      ? sprintf('%dm ago', int($ago/60))
         : $ago < 86400     ? sprintf('%dh ago', int($ago/3600))
         : $ago < 7*86400   ? sprintf('%dd ago', int($ago/86400))
         :                    strftime('%Y-%m-%d', localtime($epoch));
}

# ---------------------------------------------------------------------------
# Per-server health probe
# ---------------------------------------------------------------------------
sub check_server {
    my ($person) = @_;
    my $cfg = $plex_cfg{$person};
    my $base = "$cfg->{url}";
    my $tok  = "X-Plex-Token=$cfg->{token}";

    my %result = (
        person  => $person,
        url     => $base,
        online  => 0,
        version => '',
        name    => '',
        platform=> '',
        sections=> [],
        sessions=> [],
        errors  => [],
    );

    # --- Root ping + version ---
    my ($xml, $err) = plex_get("$base/?$tok");
    if (!$xml) {
        push @{ $result{errors} }, "Unreachable: $err";
        return \%result;
    }

    my ($root) = parse_xml($xml, "$person root");
    if ($root) {
        my %a = attrs($root);
        $result{online}   = 1;
        $result{version}  = $a{version}  // '';
        $result{name}     = $a{friendlyName} // ucfirst($person);
        $result{platform} = join(' ', grep { $_ } $a{platform}, $a{platformVersion});
    }

    # --- Library sections ---
    ($xml, $err) = plex_get("$base/library/sections?$tok");
    if (!$xml) {
        push @{ $result{errors} }, "Sections unavailable: $err";
    } else {
        my ($sroot) = parse_xml($xml, "$person sections");
        my @sections;
        if ($sroot) {
            for my $node (@{ $sroot->{_children} }) {
                next unless $node->{_tag} eq 'Directory';
                my %a = attrs($node);
                next unless $a{type} eq 'movie' || $a{type} eq 'show';

                # Count items (fast: Container-Size 0 trick)
                my $count_url = "$base/library/sections/$a{key}/all?X-Plex-Container-Start=0&X-Plex-Container-Size=0&$tok";
                my ($cxml) = plex_get($count_url);
                my $total = '?';
                if ($cxml) {
                    ($total) = ($cxml =~ /totalSize="(\d+)"/);
                    $total //= '?';
                }

                push @sections, {
                    key        => $a{key},
                    title      => $a{title},
                    type       => $a{type},
                    count      => $total,
                    scanned_at => $a{scannedAt} // '',
                };
            }
        }
        $result{sections} = \@sections;
    }

    # --- Active sessions ---
    ($xml, $err) = plex_get("$base/sessions?$tok");
    if (!$xml) {
        push @{ $result{errors} }, "Sessions unavailable: $err";
    } else {
        my ($sroot) = parse_xml($xml, "$person sessions");
        my @sessions;
        if ($sroot) {
            for my $node (@{ $sroot->{_children} }) {
                my $tag = $node->{_tag};
                next unless $tag eq 'Video' || $tag eq 'Track' || $tag eq 'Photo';
                my %va = attrs($node);

                my ($player, $user, $transcode) = (undef, undef, undef);
                for my $child (@{ $node->{_children} }) {
                    $player   = $child if $child->{_tag} eq 'Player';
                    $user     = $child if $child->{_tag} eq 'User';
                    $transcode= $child if $child->{_tag} eq 'TranscodeSession';
                }

                my %pa = $player   ? attrs($player)   : ();
                my %ua = $user     ? attrs($user)     : ();
                my %ta = $transcode? attrs($transcode) : ();

                push @sessions, {
                    title       => $va{title}         // '?',
                    user        => $ua{title}         // '?',
                    state       => $pa{state}         // '?',
                    device      => $pa{device}        // $pa{title} // '?',
                    transcoding => $transcode ? 1 : 0,
                    video_codec => $ta{videoCodec}    // '',
                    progress    => $va{viewOffset} && $va{duration}
                                    ? sprintf('%d%%', int(100 * $va{viewOffset} / $va{duration}))
                                    : '',
                };
            }
        }
        $result{sessions} = \@sessions;
    }

    return \%result;
}

# ---------------------------------------------------------------------------
# Load / Save state (for tracking server up/down changes)
# ---------------------------------------------------------------------------
sub load_state {
    return {} unless -f $STATE_FILE;
    eval { return decode_json(read_file($STATE_FILE)) };
    return {};
}

sub save_state {
    my ($state) = @_;
    eval {
        open(my $fh, '>', $STATE_FILE) or die $!;
        print $fh encode_json($state);
        close($fh);
    };
}

# ---------------------------------------------------------------------------
# Formatting helpers
# ---------------------------------------------------------------------------
sub status_icon {
    my ($online) = @_;
    return $online ? '✅' : '❌';
}

sub session_line {
    my ($s) = @_;
    my $mode = $s->{transcoding} ? '🔄 transcode' : '▶️  direct';
    my $prog = $s->{progress} ? " ($s->{progress})" : '';
    return "    $s->{user} → \"$s->{title}\"$prog [$mode on $s->{device}]";
}

# Build a plain-text report line and a Telegram markdown line simultaneously
sub render_report {
    my ($results, $prev_state, $new_state) = @_;

    my @plain_lines;
    my @tg_lines;
    my $has_problem = 0;

    my $now_str = strftime('%a %b %e, %I:%M %p', localtime);
    push @plain_lines, '=' x 65;
    push @plain_lines, " Plex Health Check  —  $now_str";
    push @plain_lines, '=' x 65;
    push @tg_lines,    "*Plex Health Check* — $now_str";

    for my $r (@$results) {
        my $person  = ucfirst($r->{person});
        my $icon    = status_icon($r->{online});
        my $name    = $r->{name} || $person;
        my $ver     = $r->{version} ? "v$r->{version}" : '';
        my $plat    = $r->{platform} || '';

        # Detect status change (up→down or down→up)
        my $was_online = $prev_state->{ $r->{person} }{online} // -1;
        my $is_online  = $r->{online} ? 1 : 0;
        $new_state->{ $r->{person} } = { online => $is_online };

        my $changed = ($was_online != -1 && $was_online != $is_online);
        $has_problem = 1 if !$is_online || @{ $r->{errors} };

        push @plain_lines, '';
        push @plain_lines, "$icon  $person ($name)  $ver  $plat";
        push @tg_lines,    '';
        push @tg_lines,    "$icon *$person* ($name) $ver";

        if (!$r->{online}) {
            push @plain_lines, "    ⚠️  SERVER OFFLINE or UNREACHABLE";
            push @tg_lines,    "    ⚠️ SERVER OFFLINE or UNREACHABLE";
            push @plain_lines, "    $_" for @{ $r->{errors} };
            push @tg_lines,    "    `$_`" for @{ $r->{errors} };
            if ($changed && !$is_online) {
                push @plain_lines, "    🔔 Status change: was ONLINE";
                push @tg_lines,    "    🔔 Status change: was ONLINE";
            }
            next;
        }

        if ($changed && $is_online) {
            push @plain_lines, "    🔔 Status change: back ONLINE";
            push @tg_lines,    "    🔔 Status change: back ONLINE";
        }

        # Sections
        for my $sec (@{ $r->{sections} }) {
            my $type_icon = $sec->{type} eq 'movie' ? '🎬' : '📺';
            my $scanned   = age_str($sec->{scanned_at});
            my $count_str = $sec->{count} ne '?' ? "$sec->{count} titles" : '? titles';
            push @plain_lines, "    $type_icon $sec->{title}: $count_str  (scanned $scanned)";
            push @tg_lines,    "    $type_icon $sec->{title}: $count_str  _(scanned $scanned)_";
        }

        # Active sessions
        my $sess_count = scalar @{ $r->{sessions} };
        if ($sess_count == 0) {
            push @plain_lines, "    💤 No active streams";
            push @tg_lines,    "    💤 No active streams";
        } else {
            push @plain_lines, "    🎥 $sess_count active stream(s):";
            push @tg_lines,    "    🎥 $sess_count active stream(s):";
            for my $s (@{ $r->{sessions} }) {
                my $line = session_line($s);
                push @plain_lines, $line;
                push @tg_lines,    $line;
            }
        }

        # Errors (non-fatal, e.g. sessions endpoint unavailable)
        for my $e (@{ $r->{errors} }) {
            push @plain_lines, "    ⚠️  $e";
            push @tg_lines,    "    ⚠️ `$e`";
        }
    }

    push @plain_lines, '';
    push @plain_lines, '=' x 65;

    return (\@plain_lines, \@tg_lines, $has_problem);
}

# ---------------------------------------------------------------------------
# Telegram sender
# ---------------------------------------------------------------------------
sub send_telegram {
    my ($lines) = @_;
    return unless $TELEGRAM_BOT_TOKEN && $TELEGRAM_CHAT_ID;

    my $text = join("\n", @$lines);
    # Telegram MarkdownV2 mode needs escaping, but we use plain Markdown (parse_mode=Markdown)
    # Truncate if needed (Telegram max message is 4096 chars)
    if (length($text) > 4000) {
        $text = substr($text, 0, 3990) . "\n…[truncated]";
    }

    my $url = "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage";
    my $resp = $UA->post($url, Content => encode_json({
        chat_id    => $TELEGRAM_CHAT_ID,
        text       => $text,
        parse_mode => 'Markdown',
    }), 'Content-Type' => 'application/json');

    unless ($resp->is_success) {
        warn "[TELEGRAM] Send failed: " . $resp->status_line . "\n";
    }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
print "Checking " . scalar(@PEOPLE) . " Plex servers...\n\n" unless $quiet;

my @results;
for my $person (@PEOPLE) {
    print "  Probing $person ($plex_cfg{$person}{url})...\n" unless $quiet;
    push @results, check_server($person);
}

my $prev_state = load_state();
my %new_state;

my ($plain_lines, $tg_lines, $has_problem) = render_report(\@results, $prev_state, \%new_state);

save_state(\%new_state);

# Print to stdout
unless ($quiet) {
    print "\n";
    print "$_\n" for @$plain_lines;
}

# Send Telegram if: forced, or any problem detected
my $should_tg = !$no_tg && $TELEGRAM_BOT_TOKEN && ($telegram || $has_problem);
if ($should_tg) {
    send_telegram($tg_lines);
    print "\n[Telegram report sent]\n" unless $quiet;
}

exit($has_problem ? 1 : 0);
