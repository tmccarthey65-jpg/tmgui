#!/usr/bin/perl
# Perl/Tk Snake -- simple arcade game
# Run: perl perl_snake.pl
use strict;
use warnings;
use Tk;

my $CELL  = 20;
my $COLS  = 30;
my $ROWS  = 20;
my $SPEED = 120;    # ms per step

my ($snake, @pending, $dir, $food, $score, $high, $alive, $paused);

my $mw = MainWindow->new(
    -title      => 'Perl/Tk Snake',
    -background => '#000000',
);

my $bar = $mw->Frame(-background => '#000000')->pack(-fill => 'x');
my $score_lbl = $bar->Label(
    -text       => '',
    -background => '#000000',
    -foreground => '#9ef',
    -font       => 'Helvetica 14 bold',
)->pack(-side => 'left', -padx => 8, -pady => 4);
$bar->Label(
    -text       => 'arrows/WASD move   p pause   space restart   q quit',
    -background => '#000000',
    -foreground => '#666',
    -font       => 'Helvetica 11',
)->pack(-side => 'right', -padx => 8);

my $c = $mw->Canvas(
    -width      => $COLS * $CELL,
    -height     => $ROWS * $CELL,
    -background => '#101418',
    -highlightthickness => 0,
)->pack(-padx => 6, -pady => 6);

# ---------- game state ----------

sub reset_game {
    my ($x, $y) = (int($COLS / 2), int($ROWS / 2));
    $snake  = [ [$x, $y], [$x - 1, $y], [$x - 2, $y] ];
    $dir    = [1, 0];
    @pending = ();
    $score  = 0;
    $alive  = 1;
    $paused = 0;
    rand_food();
    draw();
}

sub rand_food {
    my %taken;
    $taken{"$_->[0],$_->[1]"} = 1 for @$snake;
    my @free;
    for my $x (0 .. $COLS - 1) {
        for my $y (0 .. $ROWS - 1) {
            push @free, [$x, $y] unless $taken{"$x,$y"};
        }
    }
    if (@free) {
        $food = $free[ int(rand(@free)) ];
    } else {
        $food = undef;    # board full -> win
    }
}

sub queue_dir {
    my ($dx, $dy) = @_;
    return unless $alive && !$paused;
    my ($px, $py) = @pending ? @{ $pending[-1] } : @$dir;
    return if $dx == -$px && $dy == -$py;    # no 180-degree turns
    return if $dx == $px  && $dy == $py;     # ignore no-ops
    push @pending, [$dx, $dy];
}

sub tick {
    return unless $alive && !$paused;
    $dir = shift @pending if @pending;
    my ($nx, $ny) = ($snake->[0][0] + $dir->[0], $snake->[0][1] + $dir->[1]);

    if ($nx < 0 || $ny < 0 || $nx >= $COLS || $ny >= $ROWS) {
        return game_over('Hit the wall');
    }

    my $grow = $food && $nx == $food->[0] && $ny == $food->[1];
    my @body = @$snake;
    pop @body unless $grow;                  # tail vacates unless growing
    for my $seg (@body) {
        return game_over('Ate yourself') if $seg->[0] == $nx && $seg->[1] == $ny;
    }

    unshift @$snake, [$nx, $ny];
    if ($grow) {
        $score++;
        rand_food();
        draw() and return unless $food;
    } else {
        pop @$snake;
    }
    draw();
}

# ---------- rendering ----------

sub draw {
    $c->delete('all');

    # faint grid
    for my $x (0 .. $COLS) {
        $c->createLine($x * $CELL, 0, $x * $CELL, $ROWS * $CELL, -fill => '#161c22');
    }
    for my $y (0 .. $ROWS) {
        $c->createLine(0, $y * $CELL, $COLS * $CELL, $y * $CELL, -fill => '#161c22');
    }

    if ($food) {
        my ($fx, $fy) = @$food;
        $c->createOval(
            $fx * $CELL + 3, $fy * $CELL + 3,
            $fx * $CELL + $CELL - 3, $fy * $CELL + $CELL - 3,
            -fill => '#e8443a', -outline => '',
        );
    }

    my $i = 0;
    for my $seg (@$snake) {
        my ($x, $y) = @$seg;
        $c->createRectangle(
            $x * $CELL + 1, $y * $CELL + 1,
            $x * $CELL + $CELL - 1, $y * $CELL + $CELL - 1,
            -fill    => $i == 0 ? '#8ef58e' : '#3fa34d',
            -outline => '#101418',
        );
        $i++;
    }

    if ($paused && $alive) {
        $c->createText(
            $COLS * $CELL / 2, $ROWS * $CELL / 2,
            -text => 'PAUSED', -fill => '#fff', -font => 'Helvetica 28 bold',
        );
    }

    $score_lbl->configure(-text => "Score: $score    High: $high");
}

sub game_over {
    my ($why) = @_;
    $alive = 0;
    $high  = $score if $score > ($high // 0);
    draw();
    my ($w, $h) = ($COLS * $CELL, $ROWS * $CELL);
    $c->createRectangle(0, $h / 2 - 70, $w, $h / 2 + 70,
        -fill => '#000000', -outline => '#e8443a', -width => 2);
    $c->createText($w / 2, $h / 2 - 35,
        -text => 'GAME OVER', -fill => '#e8443a', -font => 'Helvetica 26 bold');
    $c->createText($w / 2, $h / 2 + 2,
        -text => "$why  --  score $score (high $high)",
        -fill => '#ddd', -font => 'Helvetica 13');
    $c->createText($w / 2, $h / 2 + 34,
        -text => 'press SPACE to play again', -fill => '#8ef58e', -font => 'Helvetica 12');
}

# ---------- input ----------

$mw->bind('<Key-Up>'    => sub { queue_dir(0, -1) });
$mw->bind('<Key-Down>'  => sub { queue_dir(0,  1) });
$mw->bind('<Key-Left>'  => sub { queue_dir(-1, 0) });
$mw->bind('<Key-Right>' => sub { queue_dir( 1, 0) });
$mw->bind('<Key-w>'     => sub { queue_dir(0, -1) });
$mw->bind('<Key-s>'     => sub { queue_dir(0,  1) });
$mw->bind('<Key-a>'     => sub { queue_dir(-1, 0) });
$mw->bind('<Key-d>'     => sub { queue_dir( 1, 0) });

$mw->bind('<space>' => sub { reset_game() unless $alive });
$mw->bind('<Key-p>' => sub {
    return unless $alive;
    $paused = !$paused;
    draw();
});
$mw->bind('<Key-q>'      => sub { $mw->destroy });
$mw->bind('<Escape>'     => sub { $mw->destroy });

$high = 0;
reset_game();
$mw->repeat($SPEED, \&tick);
$mw->after(100, sub { $mw->focus; $mw->focusForce });
$mw->MainLoop;
