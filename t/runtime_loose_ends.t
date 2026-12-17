use strict;
use warnings;
use Test::More;
use File::Temp qw(tempdir);
use Bot::MemoryStore;
use Bot::Runtime::PublicMessages qw(handle_ambient_irc_public_event);
use Bot::Runtime::ConversationMemory qw(record_outgoing_line);

{
  package DreamBot;
  sub get_nickname { 'burt_bot' }
  sub get_channels { ['#ai', '#else'] }
  sub _is_human_nick { $_[1] !~ /_bot$/i }
  sub info {}
  sub _last_activity {}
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
local $bot->{memory};
my ($error) = ask('Alice', '#ai');
like $error->[1], qr/could not check/, 'journal failure is not a clean sweep';
done_testing;
