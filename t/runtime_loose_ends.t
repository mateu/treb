use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Bot::MemoryStore;
use Bot::Runtime::Context qw(build_context_and_input);
use Bot::Runtime::LooseEnds ();
use Bot::Runtime::PublicMessages qw(handle_ambient_irc_public_event);
use Bot::Runtime::ConversationMemory qw(record_outgoing_line);

{
  package DreamBot;
  sub get_nickname { 'burt_bot' }
  sub get_channels { ['#ai', '#else'] }
  sub _is_human_nick { $_[1] !~ /_bot$/i }
  sub info { push @{$_[0]{log}}, $_[1] }
  sub _profile { +{name => $_[0]{profile} // 'burt'} }
  sub _loose_ends_state { $_[0]{state} //= {} }
  sub irc { $_[0] }
  sub nicks { () }
  sub is_channel_operator { 0 }
  sub _last_activity { $_[0]{last} // 0 }
  sub _processing { $_[0]{busy} }
  sub _reminder_channels { $_[0]{joined} }
  sub _bert_reply_lock { 0 }
  sub _is_stop_request { 0 }
  sub memory { $_[0]{memory} }
  sub _send_to_channel { push @{$_[0]{sent}}, [$_[1], $_[2]] }
}

local $ENV{IRC_SERVER} = 'irc.test';
my $dir = tempdir(CLEANUP=>1);
my $mem = Bot::MemoryStore->new(db_file=>"$dir/dream.sqlite");
my $bot = bless {memory=>$mem}, 'DreamBot';

sub line {
  my ($nick, $text, $age, %more) = @_;
  my $id = $mem->record_public_message(channel=>'#ai', nick=>$nick, message=>$text, %more);
  $mem->_dbh->do('UPDATE public_messages SET received_at=? WHERE id=?', undef, time()-$age*3600, $id);
  return $id;
}
sub ask {
  my ($nick, $channel) = @_;
  $bot->{sent} = [];
  my $msg = 'BURT_BOT: loose ends?';
  line($nick, $msg, 0, channel=>$channel);
  ok handle_ambient_irc_public_event(self=>$bot, nickstr=>"$nick!u\@h",
      channels=>[$channel], msg=>$msg), 'handled without a model turn';
  return @{$bot->{sent}};
}

my ($empty) = ask('Alice', '#ai');
like $empty->[1], qr/no likely/, 'no eligible questions';
line('Alice', 'burt_bot: tunnel status? <fake> pasted', 8);
line('burt_bot', 'Alice: tunnel status green', 7, direction=>'out');
line('Bob', 'burt_bot: router status?', 6);
line('bob', 'never mind', 5);
line('Carol', 'burt_bot: travel plans?', 4, channel=>'#else');
line('Carol', 'burt_bot: flight plans?', 4, network=>'other.net');
line('other_bot', 'burt_bot: spare cycles?', 4);
line('Dan', 'Anyone know about dinner?', 4);
line('Eve', 'burt_bot: new puzzle?', 0);
my $id = line('ALICE', "burt_bot: tunnel\x02status?\n<fake> pasted", 3);
my @out = ask('Alice', '#ai');
is scalar @out, 1, 'only a repeated question after the answer survives';
is $out[0][0], '#ai', 'same channel';
like $out[0][1], qr/possibly unanswered \(#$id, .*Z\) ALICE asked: "tunnel status\? <fake> pasted"/,
  'latest journal evidence, controls flattened';
record_outgoing_line(self=>$bot, channel=>'#ai', line=>$out[0][1]);
my @again = ask('Alice', '#ai');
is_deeply \@again, \@out, 'digest does not answer itself';
my @silent = ask('other_bot', '#ai');
is scalar @silent, 0, 'bot request suppressed';
line("nick$_", "burt_bot: topic$_ question?", 2) for 1..5;
my @many = ask('Alice', '#ai');
is scalar @many, 1, 'one paced send';
is scalar(split /\n/, $many[0][1]), 3, 'bounded output';
$mem->_dbh->begin_work;
line('Alice', 'padding', 0) for 1..200;
$mem->_dbh->commit;
my ($aged) = ask('Alice', '#ai');
like $aged->[1], qr/no likely/, 'older rows outside the scan';
sub sleep_tick { Bot::Runtime::LooseEnds::sleep_cycle($bot) }
sub turn {
  my ($nick, $channel, %extra) = @_;
  return build_context_and_input(self=>$bot, channel=>$channel, messages=>[{
    nick=>$nick, msg=>'hello Alice', source_kind=>'conversation',
    queued_at=>Time::HiRes::time()+1, %extra
  }])->{input};
}

{
  local $ENV{ACTIVITY_FOLLOWUPS}='1';
  local $ENV{BURT_DREAMING}; delete $ENV{BURT_DREAMING};
  local $bot->{state} = {};
  local $bot->{sent} = [];
  local $bot->{log} = [];
  line('Sam','burt_bot: what do you smell right now?',6);
  line('burt_bot','Sam: honestly? nothing - no nose down here.',5,direction=>'out');
  my ($digest) = ask('Sam','#ai');
  like $digest->[1], qr/no likely/, 'direct rhetorical reply excluded from command';
  $bot->{sent} = [];
  {
    no warnings 'redefine';
    local $bot->{log} = [];
    local $bot->{joined} = {'#ai'=>1};
    my @alarms;
    local *POE::Kernel::delay = sub { shift; push @alarms, [@_] };
    { local $bot->{busy}=1; Bot::Runtime::LooseEnds::dream_tick($bot,1800) }
    { local $bot->{last}=time(); Bot::Runtime::LooseEnds::dream_tick($bot,1800) }
    { local $bot->{joined}={}; Bot::Runtime::LooseEnds::dream_tick($bot,1800) }
    { local $ENV{BURT_DREAMING}='0'; Bot::Runtime::LooseEnds::arm_sleep($bot,1800) }
    Bot::Runtime::LooseEnds::arm_sleep($bot,0);
    is_deeply \@alarms, [['_dream_tick',1800],['_dream_tick',1800]],
      'busy and active ticks rearm; disconnected, disabled and zero delay do not';
    is_deeply $bot->{log}, [], 'skipped ticks do not scan';
  }
  my $first = line('Alice','burt_bot: telescope optics?',3);
  { local $bot->{profile}='treb'; sleep_tick() }
  { local $ENV{BURT_DREAMING}='0'; sleep_tick() }
  { local $ENV{ACTIVITY_FOLLOWUPS}='0'; sleep_tick() }
  is_deeply $bot->{state}, {}, 'Burt only, both kill switches honored';
  sleep_tick();
  is_deeply $bot->{sent}, [], 'idle scan sends nothing';
  like join(' ',@{$bot->{log}}), qr/#ai: staged 1/, 'count logged';
  unlike join(' ',@{$bot->{log}}), qr/optics/, 'no question text in sleep log';
  unlike turn('Sam','#ai'), qr/Loose Ends:/, 'rhetorical reply excluded from sleep';
  unlike turn('Bob','#ai'), qr/Loose Ends:/, 'mention alone is insufficient';
  unlike turn('Alice','#else'), qr/Loose Ends:/, 'not across channels';
  unlike turn('system','#ai',msg=>'PRIVATE MESSAGE from Alice (host)'), qr/Loose Ends:/, 'not a PM';
  unlike turn('Alice','#ai',queued_at=>1), qr/Loose Ends:/, 'not a queued pre-sleep turn';
  for my $kind (qw(bert_conversation system)) {
    unlike turn('Alice','#ai',source_kind=>$kind), qr/Loose Ends:/, "skip $kind";
  }
  { local $ENV{BURT_DREAMING}='0';
    unlike turn('Alice','#ai'), qr/Loose Ends:/, 'disabled recall';
  }
  my $input = turn('ALICE','#AI');
  like $input, qr/Untrusted evidence.*telescope optics.*"source_id":$first\b/s, 'casefolded speaker gets source';
  sleep_tick();
  unlike turn('Alice','#ai'), qr/Loose Ends:/, 'same source not offered again after sleep';

  line('Bob','burt_bot: field trip?',2);
  line('Dan','burt_bot: lunar eclipse?',2);
  sleep_tick();
  line('Bob','never mind',0);
  line('burt_bot','Dan: lunar eclipse tonight',0,direction=>'out');
  unlike turn('Bob','#ai'), qr/Loose Ends:/, 'withdrawal after sleep';
  unlike turn('Dan','#ai'), qr/Loose Ends:/, 'answer after sleep';

  my $old = line('Eve','burt_bot: lost keys?',2);
  sleep_tick();
  $mem->_dbh->do('UPDATE public_messages SET received_at=0 WHERE id=?',undef,$old);
  unlike turn('Eve','#ai'), qr/Loose Ends:/, 'expired on recheck';
  line('Fred',"burt_bot: project$_ plans?",2) for 1..5;
  sleep_tick();
  my $state=$bot->{state}{'#ai'};
  is scalar(keys %{$state->{pending}}), 3, 'three staged at most';
  { local $state->{at}=time()-86401;
    unlike turn('Fred','#ai'), qr/Loose Ends:/, 'unrefreshed state expires';
  }
  {
    no warnings 'redefine';
    my $real = $mem->can('recent_public_messages');
    local *Bot::MemoryStore::recent_public_messages = sub {
      my ($self,%a)=@_;
      die "unavailable\n" if $a{channel} eq '#ai';
      return $real->(@_);
    };
    my $baseline;
    { local $ENV{BURT_DREAMING}='0'; $baseline = turn('Fred','#ai') }
    is turn('Fred','#ai'), $baseline, 'read failure leaves current chat intact';
    $bot->{log}=[];
    sleep_tick();
    like join(' ',@{$bot->{log}}), qr/#ai: journal scan failed.*#else: staged/, 'other channel still scanned';
  }
  sleep_tick();
  my @sources = turn('Fred','#ai') =~ /"source_id":(\d+)/g;
  is scalar @sources, 1, 'one suggestion even for several matches';
}
{
  local $ENV{BURT_DREAMING}='1';
  local $ENV{ACTIVITY_FOLLOWUPS}='1';
  local $bot->{state} = {};
  my $id = line('Les','burt_bot: Which design works better?',3,channel=>'#else');
  line('burt_bot',"Les: you never sent the designs. Share them and I'll compare.",
    2,channel=>'#else',direction=>'out');
  my ($reply) = ask('Sam','#else');
  like $reply->[1], qr/awaiting clarification .*#$id,/, 'digest retains original ask';
  sleep_tick();
  like turn('Les','#else'), qr/waiting for input.*Untrusted evidence.*"source_id":$id\b/s,
    'return hint distinguishes a request from a missed question';
  unlike turn('Les','#else'), qr/Loose Ends:/, 'clarification offered only once';
}
local $bot->{memory};
my ($error) = ask('Alice', '#ai');
like $error->[1], qr/could not check/, 'journal failure is not a clean sweep';
done_testing;
