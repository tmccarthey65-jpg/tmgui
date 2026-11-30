#!/usr/bin/perl
use strict;
use warnings;
use Tk;
use Tk::FileSelect;
use Tk::ROText;
use File::Basename;
use File::Copy;

# Configuration
my $VERSION = '0.1';

# Main window
my $mw = MainWindow->new;
$mw->title("FileBot Mimic - Simple Media Renamer");
$mw->geometry("800x600");

# Variables
my $selected_dir = '';
my @files = ();
my %old_to_new = ();
my $preview_mode = 0;
my $type_var = 'tv';

# GUI Layout
my $top_frame = $mw->Frame()->pack(-side => 'top', -fill => 'x', -padx => 5, -pady => 5);
my $mid_frame = $mw->Frame()->pack(-side => 'top', -fill => 'both', -expand => 1, -padx => 5, -pady => 5);
my $bottom_frame = $mw->Frame()->pack(-side => 'bottom', -fill => 'x', -padx => 5, -pady => 5);

# Directory selection
$top_frame->Label(-text => "Media Directory:")->pack(-side => 'left');
my $dir_entry = $top_frame->Entry(-width => 50, -textvariable => \$selected_dir)->pack(-side => 'left', -padx => 5);
$top_frame->Button(-text => "Browse...", -command => \&browse_dir)->pack(-side => 'left');
$top_frame->Button(-text => "Scan Directory", -command => \&scan_directory)->pack(-side => 'left', -padx => 5);

# File list with scrollbar
my $list_frame = $mid_frame->Frame()->pack(-side => 'left', -fill => 'both', -expand => 1, -padx => [0,5], -pady => 5);
my $scrollbar = $list_frame->Scrollbar(-orient => 'vertical')->pack(-side => 'right', -fill => 'y', -padx => 5, -pady => 2);
my $listbox = $list_frame->Listbox(-width => 50, -height => 20, -yscrollcommand => ['set', $scrollbar])->pack(-side => 'left', -fill => 'both', -expand => 1, -padx => 5, -pady => 2);
$scrollbar->configure(-command => ['yview', $listbox]);

# Preview area
my $preview_frame = $mid_frame->Frame()->pack(-side => 'left', -fill => 'both', -expand => 1, -padx => [5,0], -pady => 5);
$preview_frame->Label(-text => "Preview (Old → New):")->pack(-anchor => 'w', -padx => 5, -pady => 2);
my $preview_text = $preview_frame->ROText(-width => 40, -height => 20, -wrap => 'word', -background => '#f0f0f0')->pack(-fill => 'both', -expand => 1, -padx => 5, -pady => 2);
$preview_frame->Label(-text => "(Double-click to edit new name)")->pack(-anchor => 'w', -padx => 5, -pady => 2);

# Controls
my $control_frame = $bottom_frame->Frame()->pack(-side => 'left', -padx => 5, -pady => 5);
$control_frame->Label(-text => "Type:")->pack(-side => 'left', -padx => 2);
my $tv_radio = $control_frame->Radiobutton(-text => "TV Show", -variable => \$type_var, -value => 'tv')->pack(-side => 'left', -padx => 2);
my $movie_radio = $control_frame->Radiobutton(-text => "Movie", -variable => \$type_var, -value => 'movie')->pack(-side => 'left', -padx => 2);
$control_frame->Label(-text => "Format:")->pack(-side => 'left', -padx => [10,2]);
my $format_entry = $control_frame->Entry(-width => 30)->pack(-side => 'left', -padx => 2);
$format_entry->insert(0, $type_var eq 'tv' ? '{show} S{season:02}E{episode:02} - {title}' : '{title} ({year})');
$control_frame->Button(-text => "Preview", -command => \&preview_rename)->pack(-side => 'left', -padx => 5);
$control_frame->Button(-text => "Apply Rename", -command => \&apply_rename, -state => 'disabled')->pack(-side => 'left', -padx => 5);

# Status bar
my $status_var = '';
my $status_label = $mw->Label(-textvariable => $status_var, -relief => 'sunken', -anchor => 'w')->pack(-side => 'bottom', -fill => 'x', -padx => 2, -pady => 2);

# Bindings
$listbox->bind('<Double-Button-1>', \&edit_new_name);
$mw->bind('<Return>', sub { preview_rename() if $preview_mode == 0; apply_rename() if $preview_mode == 1; });

# Initialize
update_status("Ready. Select a media directory and scan.");

#------------------ Subroutines ------------------

sub browse_dir {
    my $fs = $mw->FileSelect(-directory => '.', -title => "Select Media Directory");
    my $dir = $fs->Show;
    if ($dir && -d $dir) {
        $selected_dir = $dir;
        $dir_entry->delete(0, 'end');
        $dir_entry->insert(0, $dir);
        update_status("Directory selected: $dir");
    }
}

sub scan_directory {
    return unless $selected_dir && -d $selected_dir;
    
    opendir(my $dh, $selected_dir) or do {
        update_status("Error: Cannot open directory $selected_dir: $!");
        return;
    };
    
    @files = grep { !/^\./ && -f "$selected_dir/$_" } readdir($dh);
    closedir($dh);
    
    $listbox->delete(0, 'end');
    $listbox->insert('end', @files);
    $preview_text->delete('1.0', 'end');
    update_status("Scanned $selected_dir: " . scalar(@files) . " files found.");
    clear_preview();
}

sub preview_rename {
    return unless @files;
    my $type = $type_var;
    my $format = $format_entry->get;
    
    %old_to_new = ();
    $preview_text->delete('1.0', 'end');
    
    foreach my $file (@files) {
        my ($name, $path, $suffix) = fileparse($file, qr/\.[^.]*/);
        my $new_name = generate_new_name($name, $type, $format) . $suffix;
        
        # Avoid empty names
        $new_name = $file if !$new_name || $new_name eq $suffix;
        
        $old_to_new{$file} = $new_name;
        my $display = sprintf("%-40s → %-40s\n", $file, $new_name);
        $preview_text->insert('end', $display);
    }
    
    $preview_mode = 1;
    $control_frame->children->[-1]->configure(-state => 'normal'); # Apply button
    update_status("Preview generated. Review changes and click 'Apply Rename' to proceed.");
}

sub generate_new_name {
    my ($basename, $type, $format) = @_;
    
    # Clean up basename: replace dots and underscores with spaces, remove common junk
    $basename =~ s/[._]/ /g;
    $basename =~ s/\b(?:720p|1080p|2160p|4K|HDR|x264|x265|BluRay|BRRip|DVDRip|HDTV|HDrip|WEB-DL|WEBRIP|h264|h265|aac|ac3|dts|mp3)\b//gi;
    $basename =~ s/\s+/ /g;
    $basename =~ s/^\s+|\s+$//g;
    
    if ($type eq 'tv') {
        # Try to match SxxExx pattern
        if ($basename =~ /[._\- ]S?(\d{1,2})[._\- ]E?(\d{1,2})[._\- ]/i) {
            my ($season, $episode) = (sprintf("%02d", $1), sprintf("%02d", $2));
            my $show = $basename;
            $show =~ s/[._\- ]S?\d{1,2}[._\- ]E?\d{1,2}[._\- ].*//i;
            $show =~ s/[._-]+$//;
            $show =~ s/^[.\-]+//;
            $show ||= 'Unknown Show';
            
            # Try to extract title after episode number
            my $title = '';
            if ($basename =~ /[.\- ]S?\d{1,2}[.\- ]E?\d{1,2}[.\- ](.*)/i) {
                $title = $1;
                $title =~ s/[.\-]+$//;
                $title =~ s/^[.\-]+//;
                $title =~ s/\s+/ /g;
            }
            
            my %tokens = (
                show   => $show,
                season => $season,
                episode=> $episode,
                title  => $title || 'Unknown Episode',
            );
            
            return replace_tokens($format, \%tokens);
        }
        else {
            # Fallback: just clean up
            return $basename;
        }
    }
    else { # movie
        # Try to match year (four digits)
        if ($basename =~ /(?:^|[.\- ])(\d{4})(?:[.\- ]|$)/) {
            my $year = $1;
            my $title = $basename;
            $title =~ s/(?:^|[.\- ])$year(?:[.\- ]|$)//;
            $title =~ s/[.\-]+$//;
            $title =~ s/^[.\-]+//;
            $title =~ s/\s+/ /g;
            $title ||= 'Unknown Movie';
            
            my %taon = (
                title => $title,
                year  => $year,
            );
            
            return replace_tokens($format, \%taon);
        }
        else {
            # Fallback: just clean up
            return $basename;
        }
    }
}

sub replace_tokens {
    my ($format, $tokens) = @_;
    my $result = $format;
    while (my ($key, $value) = each %$tokens) {
        $result =~ s/\{$key(?::[^}]*)?\}/$value/g;
    }
    return $result;
}

sub apply_rename {
    return unless %old_to_new && $preview_mode == 1;
    
    # Check for conflicts
    my %new_name_count;
    foreach my $old (keys %old_to_new) {
        my $new = $old_to_new{$old};
        next if $old eq $new;
        $new_name_count{$new}++;
    }
    
    foreach my $new (keys %new_name_count) {
        if ($new_name_count{$new} > 1) {
            update_status("Error: Multiple files would be renamed to '$new'. Please resolve conflicts.");
            return;
        }
        if (-e "$selected_dir/$new") {
            update_status("Error: '$new' already exists in directory. Cannot rename.");
            return;
        }
    }
    
    # Perform renaming
    my $renamed = 0;
    foreach my $old (keys %old_to_new) {
        my $new = $old_to_new{$old};
        next if $old eq $new;
        
        if (move("$selected_dir/$old", "$selected_dir/$new")) {
            $renamed++;
        }
        else {
            update_status("Warning: Failed to rename '$old' to '$new': $!");
        }
    }
    
    update_status("Renamed $renamed file(s). Refreshing directory list...");
    scan_directory(); # Refresh file list
    clear_preview();
    $preview_mode = 0;
    $control_frame->children->[-1]->configure(-state => 'disabled'); # Disable apply
}

sub edit_new_name {
    return unless $preview_mode == 1;
    my $index = $listbox->curselection;
    return if $index < 0;
    
    my $old_file = $listbox->get($index);
    my $new_file = $old_to_new{$old_file} // $old_file;
    
    # Create a simple editor popup
    my $editor = $mw->Toplevel(-title => "Edit New Name");
    $editor->transient($mw);
    $editor->geometry("400x100+".($mw->rootx+100)."+".($mw->rooty+100));
    
    $editor->Label(-text => "Old:")->grid(-row => 0, -column => 0, -sticky => 'e');
    $editor->Label(-text => $old_file)->grid(-row => 0, -column => 1, -sticky => 'w');
    
    $editor->Label(-text => "New name:")->grid(-row => 1, -column => 0, -sticky => 'e');
    my $entry = $editor->Entry(-width => 30)->grid(-row => 1, -column => 1, -sticky => 'w');
    $entry->insert(0, $new_file);
    $entry->focus;
    $entry->selectionRange(0, 'end');
    
    my $btn_frame = $editor->Frame()->grid(-row => 2, -column => 0, -columnspan => 2, -pady => 10);
    $btn_frame->Button(-text => "OK", -command => sub {
        my $edited = $entry->get;
        $old_to_new{$old_file} = $edited;
        preview_rename(); # Update preview
        $editor->destroy;
    })->grid(-row => 2, -column => 0, -padx => 5);
    $btn_frame->Button(-text => "Cancel", -command => sub { $editor->destroy })->grid(-row => 2, -column => 1, -padx => 5);
}

sub clear_preview {
    $preview_text->delete('1.0', 'end');
    $preview_mode = 0;
    $control_frame->children->[-1]->configure(-state => 'disabled');
}

sub update_status {
    my $msg = shift;
    $status_var = $msg;
    $mw->update;
}

MainLoop;