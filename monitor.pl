#!/usr/bin/perl


my%map = ();
$map{"ACTION"} = "Action Movies";
$map{"COMEDY"} = "Comedy Movies";
$map{"DOCUMENTARY"} = "Documentary Movies";
$map{"DRAMA"} = "Drama Movies";
$map{"MYSTERY"} = "Mystery Movies";
$map{"FAMILY"} = "Family Movies";
$map{"SCI-FI"} = "Sci-Fi Fantasy Movies";
$map{"HOLIDAY"} = "Holiday Movies";
$map{"HORROR"} = "Horror Movies";
$map{"MUSIC"} = "Music Movies";
$map{"WESTERN"} = "Western Movies";
$map{"ROMANCE"} = "Romance Movies";
$map{"SPORTS"} = "Sports Movies";
$map{"THRILLER"} = "Thriller Movies";

#my $path_from = "/volume1/docker";
my $path_from = "/volume1/homes/tmccarthey/www/cgi-bin";

#my $path_to = "/volume1/Movies/DVD";
my $path_to = "/volume2/Movies/DVD";

my $fname = "";
my $fp = "";

while(1){
  my $t="";
  my $mkv="";
  my $tmp="";
  my $x = "$path_to/New";

  $t = `find $path_from -maxdepth 1 -name "*.mkv"`;
  $mkv = (split /\n/, $t)[0];
  $tmp = (split /\.|_/,$mkv)[-2];
  if($map{uc($tmp)}){
    $fp = join '.',split /_$tmp\./,$mkv;
	}
  else{
    $fp = $mkv;
    }

  $fname = (split /\/|\.mkv|\.MKV/,$fp)[-1];
  #print "Level_1 : $mkv\n";
  #print "FILENAME: $fname\n";
  #print "TEMP: $tmp\n";
  if($mkv =~ /_/){
    my $fd="";
    my $y="";
    $fd = $map{uc ((split /\.|_/,$mkv)[-2])};
	if($fd){
      $y=`find $path_to -maxdepth 1 -name "$fd*"`;
	  }
	if($y){
	  chop $y;
	  $y = $y.'/'.$fname;
	  if(! -e "$y"){
	    #print "FOLDER: $y\n";
		`mkdir '$y'`;
	    }
	  $y = $y.'/'.$fname."\.mkv";
	  $x=$y; 
	  }
	else{
	  $x = $x.'/'.$fname;
	  if(! -e "$x"){
	    #print "FOLDER: $x\n";
		`mkdir '$x'`;
	    }
	  $x = $x.'/'.$fname."\.mkv";
	  }
	}
  else{
    $x = $x.'/'.$fname;
    if(! -e "$x"){
      #print "FOLDER: $x\n";
	  `mkdir '$x'`;
      }
    $x = $x.'/'.$fname."\.mkv";
  }

  my $out=0;
  my $f=0;
  my $n=0;
  while(! $out && $mkv){
    $f =  -s $mkv;
    open(LOGF,">>$path_from/log.txt")
	        or die "cannot open $path_from/log.txt - $!";
    printf LOGF "Level_2 : $f $n\n";
    #print "Level_2 : $f $n\n";
    if($n == $f && $f){
      printf LOGF "MOVE: $mkv\nTO: $x\n";
      #print "MOVE: $mkv\nTO: $x\n";
  	  `mv -f $mkv "$x"`;
  	  $out=1;
  	  }
	close(LOGF);
    $n=$f;
    sleep 20;
    }
  sleep 10;
  }
