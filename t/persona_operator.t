use strict;
use warnings;
use Test::More;
use lib 'lib';
use Bot::Runtime::UtilityCommands qw(handle_public_utility_command);
use Bot::Runtime::PublicMessages qw(handle_standard_irc_public_event handle_ambient_irc_public_event);
use Bot::Runtime::Dispatch ();

# Persona settings change how a bot behaves for everyone and persist across
# restarts, so changing them from IRC needs an operator. Reading stays open.

{
  package Local::PersonaBot;
  sub new { bless { sent => [], set => [], presets => [], buffered => [] }, shift }
  sub get_nickname { 'burt_bot' }
  sub info { 1 }
  sub _last_activity { 1 }
  sub _is_human_nick { $_[1] ne 'burt_bot' }
  sub _is_filtered_bot_nick { 0 }
  sub _bert_reply_lock { 0 }
  sub _bert_reply_turn_count { 0 }
  sub _human_warm_reply_count { 0 }
  sub _human_warm_reply_expires_at { 0 }
  sub _public_thread_open_until { 0 }
  sub _persona_trait { 100 }
  sub _parse_public_addressee { return }
  sub _is_stop_request { 0 }
  sub _is_public_message_addressed_to_self { Bot::Runtime::Dispatch::is_public_message_addressed_to_self(self => $_[0], msg => $_[1]) }
  sub _utility_command_matches_me { 1 }
  sub _send_to_channel { push @{ $_[0]{sent} }, $_[2] }
  sub _buffer_message { push @{ $_[0]{buffered} }, { nick => $_[2], msg => $_[3], %{ $_[4] || {} } }; 1 }
  sub _set_persona_trait { push @{ $_[0]{set} }, [ @_[1, 2] ]; (1, "set:$_[1]=$_[2]") }
  sub _apply_persona_preset { push @{ $_[0]{presets} }, $_[1]; (1, "preset:$_[1]") }
  sub _persona_text { 'persona:full' }
  sub _persona_summary_text { 'persona:summary' }
  sub _persona_trait_text { "trait:$_[1]" }
  sub _notes_text { '' }
  sub _current_local_time_text { '' }
  sub _db_stats_text { '' }
  sub _time_text_for_zone { '' }
  sub _cpan_lookup { '' }
  sub _search_web { '' }
}

sub command {
  my ($msg, $nick, $userhost) = @_;
  my $bot = Local::PersonaBot->new;
  my $handled = handle_public_utility_command(
    self => $bot, channel => '#ai', msg => $msg, style => 'relaxed', notes_mode => 'utility_prefixed',
    nick => $nick, userhost => $userhost,
  );
  return ($bot, $handled);
}

my $refusal = 'only an operator can change persona settings.';

subtest 'nobody can change settings when no operator is configured' => sub {
  local %ENV = %ENV;
  delete @ENV{qw(BOT_OPERATORS BURT_GITHUB_WRITERS)};
  for my $msg ('burt_bot: persona set ambient_public_reply_pct 100', 'burt_bot: persona 3') {
    my ($bot, $handled) = command($msg, 'stranger', 'u@h.example');
    ok($handled, "'$msg' is handled, so it never reaches the model");
    is_deeply([ @$bot{qw(set presets)} ], [ [], [] ], 'nothing changes');
    is_deeply($bot->{sent}, ["stranger: $refusal"], 'the speaker is told why');
  }
};

subtest 'an operator can change settings; anyone else cannot' => sub {
  local $ENV{BOT_OPERATORS} = 'mateu, Olaf[w]';
  my ($bot) = command('burt_bot: persona set public_thread_window_seconds 45', 'MATEU', 'u@h.example');
  is_deeply($bot->{set}, [ [ 'public_thread_window_seconds', '45' ] ], 'operator sets a trait');
  is_deeply($bot->{sent}, ['set:public_thread_window_seconds=45'], 'and gets the confirmation');
  ($bot) = command('burt_bot: persona 2', 'olaf{w}', 'u@h.example');
  is_deeply($bot->{presets}, ['2'], 'operator applies a preset; the nick is folded');

  for my $who ('stranger', 'mateu_', 'burt_bot') {
    my ($other) = command('burt_bot: persona set bot_reply_max_turns 999999', $who, 'u@h.example');
    is_deeply($other->{set}, [], "$who cannot set a trait");
    is_deeply($other->{sent}, ["$who: $refusal"], "$who is refused");
    ($other) = command('burt_bot: persona 9', $who, 'u@h.example');
    is_deeply($other->{presets}, [], "$who cannot apply a preset");
  }
  my ($nobody) = command('burt_bot: persona set bot_reply_pct 0', undef, undef);
  is_deeply($nobody->{set}, [], 'a caller that names no speaker cannot set a trait');
  is_deeply($nobody->{sent}, [$refusal], 'and is refused');
};

subtest 'a mask pins the operator to a host' => sub {
  local $ENV{BOT_OPERATORS} = 'mateu!*@home.example.net';
  my ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', '~hunter@home.example.net');
  is_deeply($bot->{set}, [ [ 'bot_reply_pct', '10' ] ], 'the nick on its own host is an operator');
  ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', '~hunter@elsewhere.example.net');
  is_deeply($bot->{set}, [], 'the same nick from another host is not');
  is_deeply($bot->{sent}, ["mateu: $refusal"], 'and is refused');
};

subtest 'the GitHub writer list is the operator list unless BOT_OPERATORS is set' => sub {
  local %ENV = %ENV;
  delete $ENV{BOT_OPERATORS};
  local $ENV{BURT_GITHUB_WRITERS} = 'mateu';
  my ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', 'u@h.example');
  is_deeply($bot->{set}, [ [ 'bot_reply_pct', '10' ] ], 'a writer is an operator by default');
  local $ENV{BOT_OPERATORS} = 'someone-else';
  ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', 'u@h.example');
  is_deeply($bot->{set}, [], 'BOT_OPERATORS replaces that default');
  local $ENV{BOT_OPERATORS} = '';
  ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', 'u@h.example');
  is_deeply($bot->{set}, [], 'an empty BOT_OPERATORS means nobody');
  local $ENV{BOT_OPERATORS} = 'mateu!broken';
  ($bot) = command('burt_bot: persona set bot_reply_pct 10', 'mateu', 'u@h.example');
  is_deeply($bot->{set}, [], 'a malformed list means nobody');
};

subtest 'reading persona settings stays open' => sub {
  local $ENV{BOT_OPERATORS} = 'mateu';
  my %expect = ('burt_bot: persona' => 'persona:summary', 'burt_bot: persona full' => 'persona:full',
    'burt_bot: persona get bot_reply_pct' => 'trait:bot_reply_pct', 'burt_bot: persona bot_reply_pct' => 'trait:bot_reply_pct');
  for my $msg (sort keys %expect) {
    my ($bot) = command($msg, 'stranger', 'u@h.example');
    is_deeply($bot->{sent}, [ $expect{$msg} ], "anyone can run '$msg'");
  }
};

# Both public-message handlers must hand the real speaker to the command and to
# the buffered message, taken from the IRC prefix the server supplies.
subtest 'the speaker comes from the IRC prefix' => sub {
  local $ENV{BOT_OPERATORS} = 'mateu!*@home.example.net';
  for my $handler (\&handle_standard_irc_public_event, \&handle_ambient_irc_public_event) {
    my $bot = Local::PersonaBot->new;
    $handler->(self => $bot, nickstr => 'mateu!~hunter@elsewhere.example.net', channels => ['#ai'],
      msg => 'burt_bot: persona set bot_reply_pct 100', utility_style => 'relaxed');
    is_deeply($bot->{set}, [], 'a claimed nick from the wrong host changes nothing');
    $handler->(self => $bot, nickstr => 'mateu!~hunter@home.example.net', channels => ['#ai'],
      msg => 'burt_bot: persona set bot_reply_pct 100', utility_style => 'relaxed');
    is_deeply($bot->{set}, [ [ 'bot_reply_pct', '100' ] ], 'the same nick from its own host does');
    is(scalar @{ $bot->{buffered} }, 0, 'neither command reaches the model');

    $handler->(self => $bot, nickstr => 'alice!ident@host.example.org', channels => ['#ai'], msg => 'burt_bot: hello there');
    is_deeply([ @{ $bot->{buffered}[0] }{qw(nick userhost source_kind)} ], [ 'alice', 'ident@host.example.org', 'conversation' ],
      'a conversation message keeps its user@host');
  }
  my $bot = Local::PersonaBot->new;
  handle_ambient_irc_public_event(self => $bot, nickstr => 'carol!c@cafe.example.org', channels => ['#ai'], msg => 'lunch anyone?');
  is($bot->{buffered}[0]{userhost}, 'c@cafe.example.org', 'an unaddressed ambient message keeps it too');
};

done_testing;
