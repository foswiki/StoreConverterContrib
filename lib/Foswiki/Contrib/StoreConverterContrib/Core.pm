# Extension for Foswiki - The Free and Open Source Wiki, http://foswiki.org/
#
# StoreConverterContrib is Copyright (C) 2025-2026 Michael Daum http://michaeldaumconsulting.com
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
# GNU General Public License for more details, published at
# http://www.gnu.org/copyleft/gpl.html

package Foswiki::Contrib::StoreConverterContrib::Core;

=begin TML

---+ package Foswiki::Contrib::StoreConverterContrib::Core

=cut

use strict;
use warnings;

use Foswiki::Func ();
use Foswiki::Meta ();
use Foswiki::Store::File ();
use Encode ();
use POSIX;
use Error qw(:try);
use Data::Dump qw(dump);
#use Encode::Detect::Detector ();

=begin TML

---++ ClassMethod new() -> $core

constructor for a service object

=cut

sub new {
  my ($class, $session) = @_;

  my $this = bless({
    _session => $session,
  }, $class);

  # trap SIGINT
  $SIG{INT} = sub {
    $this->writeInfo(1, "got interrupted ... finishing work");
    $this->{_trappedSignal} = 1; # will be detected by loops further down
  };

  return $this;
}

=begin TML

---++ ObjectMethod convertStore() 

entry point to the converter for the commandline tool.
available parameters:

   * verbose: verbose output (default off)
   * quiet: no output (default off)
   * dry: no changes (default off)0
   * procs: number of processes to spread work on (default 1)
   * oldStore: old store implementation (default $Foswiki::cfg{Store}{Implementation})
   * oldEncoding: old charset encoding
   * oldDataDir: topics directory used with the old store (default $Foswiki::cfg{DataDir})
   * oldPubDir: attachments directory used with the old store (default $Foswiki::cfg{PubDir})
   * newStore: new store implementation (default $Foswiki::cfg{Store}{Implementation})
   * newEncoding: new charset encoding (default $Foswiki::cfg{Store}{Encoding} or 'utf-8')
   * newDataDir: topics directory used with the new store (default $Foswiki::cfg{DataDir})
   * newPubDir: attachments directory used with the new store (default $Foswiki::cfg{PubDir})
   * web: web to be converted (default all webs)
   * includeWeb: regular expressions web must match to be converted (default undefined)
   * excludeWeb: regular expression web must not match (default undefined)
   * includeTopic: regular expression web.topics must match to be converted (default undefined)
   * excludeTopic: regular expression web.topics must not match (default undefined)c

=cut

sub convertStore {
  my $this = shift;

  my $request = Foswiki::Func::getRequestObject();
  my $web = $request->param("web");

  $this->{_verbose} = Foswiki::Func::isTrue($request->param("verbose"), 0);
  $this->{_quiet} = Foswiki::Func::isTrue($request->param("quiet"), 0);
  $this->{_dry} = Foswiki::Func::isTrue($request->param("dry"), 0);

  $this->{_oldStoreImpl} = $request->param("oldStore") || $Foswiki::cfg{Store}{Implementation};
  $this->{_newStoreImpl} = $request->param("newStore") || $Foswiki::cfg{Store}{Implementation};

  $this->{_oldDataDir} = $request->param("oldDataDir") || $Foswiki::cfg{DataDir};
  $this->{_newDataDir} = $request->param("newDataDir") || $Foswiki::cfg{DataDir};

  $this->{_oldPubDir} = $request->param("oldPubDir") || $Foswiki::cfg{PubDir};
  $this->{_newPubDir} = $request->param("newPubDir") || $Foswiki::cfg{PubDir};

  $this->{_includeWeb} = $request->param("includeWeb");
  $this->{_excludeWeb} = $request->param("excludeWeb");
  $this->{_includeTopic} = $request->param("includeTopic");
  $this->{_excludeTopic} = $request->param("excludeTopic");
  $this->{_numProcs} = $request->param("procs") || 1;

  $this->{_oldEncoding} = $request->param("oldEncoding") || $Foswiki::cfg{Store}{Encoding} || 'utf-8';
  $this->{_newEncoding} = $request->param("newEncoding") || $Foswiki::cfg{Store}{Encoding} || 'utf-8';

  $this->{_normalizeCuids} = Foswiki::Func::isTrue($request->param("normalizeCuids"), 0);

  $this->{_level} = 1;
  $this->{_level} = 0 if $this->{_quiet};
  $this->{_level} = 2 if $this->{_verbose};

  die "ERROR: please specify a store implementation" unless defined $this->{_oldStoreImpl} && defined $this->{_newStoreImpl};
  die "ERROR: cannot convert $this->{_oldStoreImpl} onto itself." if $this->{_oldStoreImpl} eq $this->{_newStoreImpl};

  eval "require $this->{_oldStoreImpl}";
  die "ERROR: unable to load old store implementation: $@" if $@;

  eval "require $this->{_newStoreImpl}";
  die "ERROR: unable to load new store implementation: $@" if $@;

  $this->{_oldStore} = $this->{_oldStoreImpl}->new();
  $this->{_newStore} = $this->{_newStoreImpl}->new();

  $this->writeInfo(2, "### converting store from $this->{_oldStoreImpl} to $this->{_newStoreImpl}");
  $this->writeInfo(2, "### converting charset from $this->{_oldEncoding} to $this->{_newEncoding}") 
    if $this->{_oldEncoding} && $this->{_oldEncoding} ne $this->{_newEncoding};
  $this->writeInfo(2, "### copying topics from $this->{_oldDataDir} to $this->{_newDataDir}");
  $this->writeInfo(2, "### copying attachments from $this->{_oldPubDir} to $this->{_newPubDir}");

  die "ERROR: cannot use the same DataDir for old and new store" if $this->{_oldDataDir} eq $this->{_newDataDir};
  die "ERROR: cannot use the same PubDir for old and new store" if $this->{_oldPubDir} eq $this->{_newPubDir};

  my $context = Foswiki::Func::getContext();

  # WARNING: you need to disable FlexWebListPlugin in LocalSite.cfg
  if ($context->{FlexWebListPlugin}) {
    print STDERR "ERROR: FlexWebListPlugin still enabled\n";
    return;
  }

  # disable OOB in PlainFile store
  $Foswiki::cfg{Extensions}{PlainFileStoreContrib}{IngoreOutOfBandChanges} = 0;

  # disabling plugins known to cause problems
  foreach my $plugin (qw(QMPlugin DBCachePlugin ClassificationPlugin AttachContentPlugin MentionsPlugin MetaDataPlugin SolrPlugin)) {
    if ($context->{$plugin."Enabled"}) {
      $this->writeInfo(2, "### disabling plugin $plugin");
      $Foswiki::cfg{$plugin}{Enabled} = 0;
    }
  }

  my @webs = ();

  $this->useOldStore();
  if ($web) {
    push @webs, $web;
  } else {
    @webs = Foswiki::Func::getListOfWebs()
  }

  @webs = grep {/$this->{_includeWeb}/} @webs if $this->{_includeWeb};
  @webs = grep {!/$this->{_excludeWeb}/} @webs if $this->{_excludeWeb};

  my $stats = {
    totalWebs => scalar(@webs),
    webs => 0,
    topics => 0,
  };

  # create webs first
  $this->useNewStore();
  foreach my $web (sort @webs) {
    unless (Foswiki::Func::webExists($web)) {
      my $webObject = $this->getMeta($web);
      $webObject->populateNewWeb(undef, {
        dontlog => 1
      }) unless $this->{_dry};
    }
  }

  foreach my $web (sort @webs) {
    $stats->{webs} += $this->convertWeb($web, $stats);
    last if $this->{_trappedSignal};
  }

  $this->writeInfo(1, "### converted $stats->{topics} topic(s) in $stats->{webs} web(s)");
}

=begin TML

---++ ObjectMethod convertWeb($web, $stats) -> $boolean

convers a web, returns true on success

=cut

sub convertWeb {
  my ($this, $web, $stats) = @_;

  $this->useOldStore();
  return 0 unless Foswiki::Func::webExists($web);

  $this->writeInfo(1, "### processing web $web");

  my $i = 1;
  my @allTopics = sort map { "$web.$_" } Foswiki::Func::getTopicList($web);
  @allTopics = grep {/$this->{_includeTopic}/} @allTopics if $this->{_includeTopic};
  @allTopics = grep {!/$this->{_excludeTopic}/} @allTopics if $this->{_excludeTopic};
  @allTopics = map { 
    my $tmp = $_; 
    $tmp =~ s/^.*\.(.*?)$/$1/; 
    {index => $i++, topic => $tmp} 
  } @allTopics;

  my $total = scalar(@allTopics);
  $stats->{topics} += $total;
  $stats->{totalTopics}{$web} = $total;
  $this->writeInfo(2, "... total number of topics in web $web: $total");

  my @topics;
  my $pid;
  if ($this->{_numProcs} > 1) {
    my $partSize = floor($total / $this->{_numProcs});
    my $rest = $total % $this->{_numProcs};
    my $numWorkers = 0;

    # spawn worker proceses
    foreach (my $i = 0; $i < $this->{_numProcs}; $i++) {
      my $len = $partSize + ($i < $rest  ? 1 : 0);
      next unless $len;

      @topics = splice(@allTopics, 0, $len);
      $pid = fork();
      die "cannot fork" unless defined $pid;
      last unless $pid;
      $numWorkers++;
      $this->writeInfo(2, "... worker $numWorkers started, pid=$pid");
    }

    # only parent process
    if ($pid) {
      $this->writeInfo(2, "### waiting for $numWorkers worker(s)");
      for my $i (1 .. $numWorkers) {
         $pid = wait();
         $this->writeInfo(2, "... worker $pid finished");
      }
      $this->writeInfo(2, "... all workers finished");
      return 1;
    }
    
  } else {
    $this->writeInfo(2, "### running in single process mode");
    @topics = @allTopics;
  }

  # start worker
  $this->writeInfo(2, "... processing ".scalar(@topics)." topic(s)");

  $stats->{_topicIndex} = 0;
  foreach my $entry (sort {$a->{index} <=> $b->{index}} @topics) {
    my $topic = $entry->{topic};
    $stats->{_topicIndex} = $entry->{index};
    try {
      $this->convertTopic($web, $topic, $stats);
      $this->convertAttachments($web, $topic, $stats);
    } catch Error with {
      $this->writeInfo(0, "ERROR: converting topic $web.$topic - ".shift);
    };
    last if $this->{_trappedSignal};
  }

  # end worker
  exit if defined $pid;

  return 1;
}

=begin TML

---++ ObjectMethod convertTopic($web, $topic, $stats) -> $boolean

converts a topic, returns true on success

=cut

sub convertTopic {
  my ($this, $web, $topic, $stats) = @_;

  # test source
  $this->useOldStore();
  my $oldMeta = $this->getMeta($web, $topic);
  my $oldInfo = $oldMeta->getRevisionInfo();

  unless ($oldInfo->{version}) {
    $this->writeInfo(1, "### ERROR: $web.$topic does not exist in old store?");
    return 0;
  }

  # test target
  $this->useNewStore();
  my $newMeta = $this->getMeta($web, $topic);
  my $newInfo = $newMeta->getRevisionInfo();

  if ($newInfo->{version}) {
    if ($topic eq 'WebPreferences') {
      $this->resetTopic($newMeta);
      $newInfo->{version} = 0;
    } else {
      if ($oldInfo->{version} <= $newInfo->{version}) {
        $this->writeInfo(2, "... skipping $web.$topic");
        return 0;
      }
    }
  }

  # init source
  $this->useOldStore();
  my $meta = $this->getMeta($web, $topic);
  my $it = $oldMeta->getRevisionHistory();
  my @revs = $it->all;
  my $maxRev = $revs[0];
  $this->writeInfo(1, "### ($stats->{_topicIndex}/$stats->{totalTopics}{$web}) - processing topic $web.$topic with $maxRev revision(s)");

  foreach my $rev (reverse @revs) {
    if ($newInfo && $rev <= $newInfo->{version}) {
      $this->writeInfo(2, "... skipping $rev");
      next;
    }
    #$this->writeInfo(2, "... version $rev/$maxRev of $web.$topic");

    # read source
    $meta->loadVersion($rev);

    my ($date, $author, $rev, $comment) = $meta->getRevisionInfo();
    my $info = $meta->get("TOPICINFO");
    $author = _decodeCuid($author) if $this->{_normalizeCuids};

    # write target
    $this->useNewStore();
    $meta->saveAs(
      author  => $author,
      forcedate => $date,
      comment => $rev == $maxRev ? $info->{comment} : $comment,
      dontlog => 1,
      forcenewrevision => 1,
      nohandlers => 1,
      nolock => 1,
    ) unless $this->{_dry};

    $meta->unload();
    $this->useOldStore();
    last if $this->{_trappedSignal};
  }
  return 1;
}

=begin TML

---++ ObjectMethod resetTopic($meta) 

reduce a topic to its first revision by deleting all previous revisions

=cut

sub resetTopic {
  my ($this, $meta) = @_;

  my $web = $meta->web;
  my $topic = $meta->topic;

  $this->writeInfo(2, "... resetting $web.$topic");
  my $info = $meta->getRevisionInfo();

  for (my $rev = $info->{version}; $rev > 1; $rev--) {
    $meta->deleteMostRecentRevision(dontlog => 1)
      unless $this->{_dry};
  }

  $meta->unload();
}

=begin TML

---++ ObjectMethod convertAttachments($web, $topic, $stats) -> $boolean

converts all attachments of a topic, returns true on success

=cut

sub convertAttachments {
  my ($this, $web, $topic, $stats) = @_;

  $this->useOldStore();

  my $meta = $this->getMeta($web, $topic);
  my @atts = $this->getAttachments($web, $topic);
  my $numAttachments = 0;
  $stats->{totalAttachments}{$web."::".$topic} = scalar(@atts);
  $stats->{_attachmentIndex} = 0;
  foreach my $name (@atts) {
    $stats->{_attachmentIndex}++;
    try {
      $numAttachments += $this->convertAttachment($meta, $name, $stats);
    } catch Error with {
      $this->writeInfo(0, "ERROR: converting attachment $name of $web.$topic - ".shift);
    };
  }

  $this->useOldStore();
  return $numAttachments;
}

=begin TML

---++ ObjectMethod convertAttachment($meta, $attachment, $stats) -> $boolean

converts a single attachment

=cut

sub convertAttachment {
  my ($this, $meta, $attachment, $stats) = @_;

  my $web = $meta->web;
  my $topic = $meta->topic;

  # test source
  $this->useOldStore();

  unless (Foswiki::Func::attachmentExists($web, $topic, $attachment)) {
    $this->writeInfo(1, "### ERROR: attachment $attachment does not exist at $web.$topic old store?");
    return 0;
  }

  # test target
  $this->useNewStore();
  if (Foswiki::Func::attachmentExists($web, $topic, $attachment)) {
    $this->writeInfo(2, "... skipping $attachment");
    return 0;
  }

  # init source
  $this->useOldStore();

  $meta->loadVersion();
  my $it = $meta->getRevisionHistory($attachment);
  my $info = $meta->get("FILEATTACHMENT", $attachment);

  my @revs = $it->all;
  my $maxRev = $revs[0];
  #$this->writeInfo(1, "### ($stats->{_attachmentIndex}/".$stats->{totalAttachments}{$web."::".$topic}.") - processing attachment $attachment on $web.$topic with $maxRev revision(s)");

  foreach my $rev (reverse @revs) {
    #$this->writeInfo(2, "... version $rev/$maxRev of $attachment at $web.$topic");

    my $revInfo = $meta->getRevisionInfo($attachment, $rev);
    $revInfo->{author} = _decodeCuid($revInfo->{author}) 
      if $this->{_normalizeCuids};

    my $fh = $meta->openAttachment($attachment, '<', version => $rev);
    my $data = do { local $/; <$fh> };
    close $fh;

    #die "no data in $rev of $attachment" unless defined $data;
    $data //= "";
    
    $fh = File::Temp->new();
    print $fh $data;
    seek($fh, 0, 0);
    my $size = (stat($fh->filename))[7];

    $this->useNewStore();
    my $opts = {
      name => $attachment,
      stream => $fh,
      file => $fh->filename,
      filesize => $size,
      filedate => $revInfo->{date} // $revInfo->{filedate} // time(),
      comment => $revInfo->{comment} // $info->{comment} // '',
      author => $revInfo->{author},
      dontlog => 1,
      notopicchange => 1,
      nohandlers => 1,
    };

    $meta->attach(%$opts) unless $this->{_dry};

    $this->useOldStore();

    close $fh
  }

  return 1;
}

=begin TML

---++ ObjectMethod useOldStore() 

switch core to old store impl

=cut

sub useOldStore {
  my $this = shift;

  $this->{_session}{store} = $this->{_oldStore};
  $Foswiki::cfg{DataDir} = $this->{_oldDataDir};
  $Foswiki::cfg{PubDir} = $this->{_oldPubDir};
  $Foswiki::cfg{Store}{Encoding} = $this->{_oldEncoding};

  # swap meta cache
  $this->{_newMetaCache} = $this->{_session}{metaCache} if $this->{_session}{metaCache};
  $this->{_session}{metaCache} = undef;
  $this->{_session}{metaCache} = $this->{_oldMetaCache} if $this->{_oldMetaCache};
}

=begin TML

---++ ObjectMethod useNewStore() 

switch core to new store impl

=cut

sub useNewStore {
  my $this = shift;

  $this->{_session}{store} = $this->{_newStore};
  $Foswiki::cfg{DataDir} = $this->{_newDataDir};
  $Foswiki::cfg{PubDir} = $this->{_newPubDir};
  $Foswiki::cfg{Store}{Encoding} = $this->{_newEncoding};

  # swap meta cache
  $this->{_oldMetaCache} = $this->{_session}{metaCache} if $this->{_session}{metaCache};
  $this->{_session}{metaCache} = undef;
  $this->{_session}{metaCache} = $this->{_newMetaCache} if $this->{_newMetaCache};
}

# sub convertString {
#   my ($this, $string) = @_;
#
#   return unless $this->{_oldEncoding} && $this->{_oldEncoding} ne $this->{_newEncoding};
#   return unless defined $string;
#
#   my $oldEncoding = $this->{_oldEncoding};
#
#   my $detectedEncoding = Encode::Detect::Detector::detect($string);
#   if ($detectedEncoding && $detectedEncoding !~ /^$oldEncoding$/i) {
#     $this->writeInfo(1, "Warning: encoding $oldEncoding overridden by detected encoding $detectedEncoding");
#     $oldEncoding = $detectedEncoding;
#   }
#
#   my $newString;
#   eval { $newString = Encode::decode($oldEncoding, $string, Encode::FB_CROAK); };
#   if ($@) {
#     $this->writeInfo(1, "ERROR: broken encoding detected in falling back to HTML entities: $@");
#     $newString = Encode::decode($oldEncoding, $string, Encode::FB_HTMLCREF);
#   }
#
#   return Encode::encode_utf8($newString);
# }

=begin TML

---++ ObjectMethod getAttachments($web, $topic) -> @atts

=cut

sub getAttachments {
  my ($this, $web, $topic) = @_;

  my $file = _getDataDir($web, $topic);

  my $data = Foswiki::Func::readFile($file);
  my @atts = ();

  while ($data =~ /^%META:FILEATTACHMENT\{(.*?)\}%$/gm) {
    #my $string = $1; #Encode::decode_utf8($1);
    my $string = $1;
    $string = Encode::decode($this->{_oldEncoding}, $string);
    my $attInfo = Foswiki::Store::File::_extractRevInfo($string); 
    push @atts, $attInfo->{name};
  }

  return @atts;
}

=begin TML

---++ ObjectMethod getMeta($web, $topic) -> $meta

createa a new Foswiki::Meta object for this session

=cut

sub getMeta {
  my ($this, $web, $topic) = @_;

  return Foswiki::Meta->new($this->{_session}, $web, $topic);
}

=begin TML

---++ ObjectMethod writeInfo($level, $msg) 

=cut

sub writeInfo {
  my ($this, $level, $msg) = @_;

  print STDERR "$msg\n" if $level <= $this->{_level};
}

### static functions
sub _getDataDir {
  my ($web, $topic) = @_;

  $web =~ s/\./\//g;
  return $Foswiki::cfg{DataDir}.'/'.$web.'/'.$topic.'.txt';
}

sub _getStoreDir {
  my ($web, $topic, $attachment) = @_;

  return $Foswiki::cfg{PubDir}.'/'.$web.'/'.$topic.'/'.$attachment.'/.store/' if $attachment;
  return $Foswiki::cfg{DataDir}.'/'.$web.'/.store/'.$topic.'/';
}

sub _getPubDir {
  my ($web, $topic, $name) = @_;

  return $Foswiki::cfg{PubDir}.'/'.$web.'/'.$topic.'/'.($name?$name:"");
}

sub _decodeCuid {
  my $text = shift;

  return unless defined $text;

  $text =~ s/_([0-9a-f][0-9a-f])/chr(hex($1))/ge 
    unless $text =~ /^BaseUserMapping/;

  return $text;
}

1;
