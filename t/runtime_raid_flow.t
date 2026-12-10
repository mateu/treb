use strict;
use warnings;
use Test::More;

use lib 'lib';

# Stub POE::Kernel so the rate-limit retry path can be exercised without
# requiring the full POE distribution.
BEGIN { $INC{'POE/Kernel.pm'} = 1 }
{ package POE::Kernel; our @delayed; sub delay { push @POE::Kernel::delayed, [ @_[1..$#_] ]; 1 } }

use Bot::Runtime::RaidFlow qw(do_raid);

{
  package Local::RaidFlowMemory;

  sub new { bless { rows => [] }, shift }

  sub store_conversation {
    my ($self, %row) = @_;
    push @{$self->{rows}}, { %row };
    return 1;
  }
}

{
  package Local::RaidFlowEngine;

  sub new { bless { has_rate_limit => 0 }, shift }
  sub has_rate_limit { return $_[0]->{has_rate_limit} }
}

{
  package Local::RaidFlowFuture;

  sub new { bless {}, shift }
  sub get { return 1 }
}

{
  package Local::RaidFlowRaider;

  sub new {
    my ($class, %args) = @_;
    return bless {
      replies => $args{replies} || [],
      engine  => Local::RaidFlowEngine->new,
      plugins => $args{plugins} || [],
      history => $args{history} || [],
      session_history => $args{session_history} || [],
      session_embeddings => $args{session_embeddings} || [],
    }, $class;
  }

  sub history { $_[0]{history} = $_[1] if @_ > 1; return $_[0]{history} }
  sub session_history { return $_[0]{session_history} }
  sub _session_embeddings { return $_[0]{session_embeddings} }

  sub raid {
    my ($self, $prompt) = @_;
    push @{$self->{history}}, { role => 'user', content => $prompt };
    push @{$self->{session_history}}, { role => 'user', content => $prompt };
    push @{$self->{session_embeddings}}, undef;
    my $next = shift @{$self->{replies}};
    die "No queued raid response for prompt: $prompt" unless defined $next;
    die $next->{die} if ref($next) eq 'HASH' && exists $next->{die};
    return $next->() if ref($next) eq 'CODE';
    return $next;
  }

  sub active_engine { return $_[0]->{engine} }
  sub plugin_instances { return $_[0]->{plugins} }
}

{
  package Local::RaidFlowBot;

  sub new {
    my ($class, %args) = @_;
    my $raider = exists $args{raider}
      ? $args{raider}
      : Local::RaidFlowRaider->new(replies => $args{replies} || []);
    return bless {
      _pending_raid                 => $args{pending},
      _rate_limit_wait              => 0,
      _processing                   => 1,
      _persona                      => { non_substantive_allow_pct => 0 },
      _store_system_rows_enabled    => 1,
      _store_non_substantive_rows_enabled => 1,
      _store_empty_response_rows_enabled   => 1,
      _bert_reply_turn_count        => 0,
      _bert_reply_lock              => 0,
      sent                          => [],
      info                          => [],
      errors                        => [],
      scheduled                     => 0,
      cleanup_log                   => [],
      memory                        => Local::RaidFlowMemory->new,
      raider                        => $raider,
      setup_calls                   => 0,
      setup_fail                    => $args{setup_fail},
      setup_replies                 => $args{setup_replies} || [],
      raider_channel_histories       => { entries => {}, tick => 0 },
    }, $class;
  }

  sub _pending_raid {
    my ($self, $value) = @_;
    $self->{_pending_raid} = $value if @_ > 1;
    return $self->{_pending_raid};
  }

  sub _rate_limit_wait {
    my ($self, $value) = @_;
    $self->{_rate_limit_wait} = $value if @_ > 1;
    return $self->{_rate_limit_wait};
  }

  sub _processing {
    my ($self, $value) = @_;
    $self->{_processing} = $value if @_ > 1;
    return $self->{_processing};
  }

  sub _raid_in_progress {
    my ($self, $value) = @_;
    $self->{_raid_in_progress} = $value if @_ > 1;
    return $self->{_raid_in_progress} ? 1 : 0;
  }

  sub _raider {
    my ($self, $value) = @_;
    $self->{raider} = $value if @_ > 1;
    return $self->{raider};
  }

  sub _raider_channel_histories {
    my ($self, $value) = @_;
    $self->{raider_channel_histories} = $value if @_ > 1;
    return $self->{raider_channel_histories};
  }

  sub _setup_raider {
    my ($self) = @_;
    $self->{setup_calls}++;
    die $self->{setup_fail} if defined $self->{setup_fail};
    if (!$self->{raider}) {
      $self->{raider} = Local::RaidFlowRaider->new(replies => $self->{setup_replies});
    }
    return Local::RaidFlowFuture->new;
  }

  sub _default_channel { return '#ai' }

  sub _send_to_channel {
    my ($self, $channel, $msg) = @_;
    push @{$self->{sent}}, { channel => $channel, msg => $msg };
    return 1;
  }

  sub _schedule_pending_buffers {
    my ($self) = @_;
    $self->{scheduled}++;
    return 1;
  }

  sub info {
    my ($self, $msg) = @_;
    push @{$self->{info}}, $msg;
    return 1;
  }

  sub error {
    my ($self, $msg) = @_;
    push @{$self->{errors}}, $msg;
    return 1;
  }

  sub _clean_text_for_irc { return $_[1] }

  sub _log_cleanup_change {
    my ($self, $label, $before, $after) = @_;
    push @{$self->{cleanup_log}}, [$label, $before, $after];
    return 1;
  }

  sub _log_cleanup_empty {
    my ($self, $before, $after) = @_;
    push @{$self->{cleanup_log}}, ['empty', $before, $after];
    return 1;
  }

  sub _is_non_substantive_output {
    my ($self, $text) = @_;
    return 0 unless defined $text;
    return $text =~ /^\s*(?:\.\.\.|\(.*?\))\s*$/ ? 1 : 0;
  }

  sub _is_filtered_bot_nick {
    my ($self, $nick) = @_;
    return (($nick // '') eq 'burt_bot') ? 1 : 0;
  }

  sub _persona_trait {
    my ($self, $key) = @_;
    return $self->{_persona}{$key};
  }

  sub _store_system_rows_enabled { return $_[0]->{_store_system_rows_enabled} }
  sub _store_non_substantive_rows_enabled { return $_[0]->{_store_non_substantive_rows_enabled} }
  sub _store_empty_response_rows_enabled { return $_[0]->{_store_empty_response_rows_enabled} }

  sub memory { return $_[0]->{memory} }

  sub _bert_reply_turn_count {
    my ($self, $value) = @_;
    $self->{_bert_reply_turn_count} = $value if @_ > 1;
    return $self->{_bert_reply_turn_count};
  }

  sub _bert_reply_lock {
    my ($self, $value) = @_;
    $self->{_bert_reply_lock} = $value if @_ > 1;
    return $self->{_bert_reply_lock};
  }
}

{
  package Local::TerminalSilenceResult;
  use overload '""' => sub { 'Cancelled' }, fallback => 1;
  sub new { bless {}, shift }
  sub is_cancelled { 1 }
}

{
  package Local::TerminalSilencePlugin;
  sub new { bless {}, shift }
  sub terminal_silence_requested { 1 }
}

{
  my $raider;
  $raider = Local::RaidFlowRaider->new(
    history => [{ role => 'system', content => 'outside baseline' }],
    replies => [
      sub { is(scalar(@{$raider->history}), 1, 'first target starts with isolated history'); 'mateu-test first' },
      sub { is(scalar(@{$raider->history}), 1, '#ai does not receive #mateu-test history'); 'ai first' },
      sub { like($raider->history->[0]{content}, qr/mateu-test first/, '#mateu-test retains its own continuity'); 'mateu-test second' },
      sub { die '429 rate limit' },
      sub { like($raider->history->[0]{content}, qr/ai first/, '429 retry restores the originating channel history'); 'ai retry' },
    ],
  );
  my $bot = Local::RaidFlowBot->new(
    raider => $raider,
    pending => { input => 'mateu-test first', channel => '#mateu-test', messages => [
      { nick => 'mateu', channel => '#mateu-test', msg => 'one', source_kind => 'conversation' },
    ] },
  );
  do_raid(self => $bot);
  is($raider->history->[0]{content}, 'outside baseline', 'normal return restores caller history');

  $bot->_pending_raid({ input => 'ai first', channel => '#ai', messages => [
    { nick => 'mateu', channel => '#ai', msg => 'two', source_kind => 'conversation' },
  ] });
  $bot->_processing(1);
  do_raid(self => $bot);
  $bot->_pending_raid({ input => 'mateu-test second', channel => '#mateu-test', messages => [
    { nick => 'mateu', channel => '#mateu-test', msg => 'three', source_kind => 'conversation' },
  ] });
  $bot->_processing(1);
  do_raid(self => $bot);

  $bot->_pending_raid({ input => 'ai rate limit', channel => '#ai', messages => [
    { nick => 'mateu', channel => '#ai', msg => 'four', source_kind => 'conversation' },
  ] });
  $bot->_processing(1);
  do_raid(self => $bot);
  is($raider->history->[0]{content}, 'outside baseline', '429 return restores caller history');
  $bot->_processing(1);
  do_raid(self => $bot);

  for my $n (1..17) {
    my $many = Local::RaidFlowRaider->new(replies => ['ok']);
    my $many_bot = Local::RaidFlowBot->new(raider => $many, pending => {
      input => "target $n", channel => "#target$n", messages => [
        { nick => 'mateu', channel => "#target$n", msg => 'chat', source_kind => 'conversation' },
      ],
    });
    $many_bot->{raider_channel_histories} = $bot->{raider_channel_histories};
    do_raid(self => $many_bot);
  }
  my $entries = $bot->{raider_channel_histories}{entries};
  ok(keys(%$entries) <= 16, 'channel history store is bounded by LRU');
  ok(!grep(/#mateu-test\z/, keys %$entries), 'least-recently-used channel history is evicted deterministically');

  my $error_raider = Local::RaidFlowRaider->new(
    history => [{ role => 'system', content => 'exception baseline' }],
    replies => [{ die => 'ordinary raider exception' }],
  );
  my $error_bot = Local::RaidFlowBot->new(raider => $error_raider, pending => {
    input => 'explode', channel => '#error', messages => [
      { nick => 'mateu', channel => '#error', msg => 'explode', source_kind => 'conversation' },
    ],
  });
  do_raid(self => $error_bot);
  is($error_raider->history->[0]{content}, 'exception baseline', 'raider exception restores caller history');
}

{
  my $raider = Local::RaidFlowRaider->new(
    replies => [Local::TerminalSilenceResult->new],
    plugins => [Local::TerminalSilencePlugin->new],
  );
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => '<system> a bot joined',
      channel => '#mateu-test',
      messages => [
        { nick => 'system', channel => '#mateu-test', msg => 'joined', source_kind => 'system' },
      ],
    },
    raider => $raider,
  );

  do_raid(self => $bot, max_line => 400, silent_name => 'Treb');

  is(scalar @{$bot->{sent}}, 0, 'terminal stay_silent cancellation emits no IRC fallback');
  is($bot->_pending_raid, undef, 'terminal stay_silent clears pending raid');
  is($bot->_processing, 0, 'terminal stay_silent resets processing');
  is($bot->{scheduled}, 1, 'terminal stay_silent schedules the next pending buffer');
  like(join("\n", @{$bot->{info}}), qr/Treb chose to stay silent/, 'terminal stay_silent is logged as silence');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' },
      ],
    },
    replies => ['hello'],
  );

  my $consumed = 0;
  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
    silent_name => 'Bert',
    allow_bert_non_substantive => 1,
    on_bert_reply_consumed => sub { $consumed++ },
  );

  is($bot->{sent}[0]{msg}, 'hello', 'sends cleaned answer');
  is($consumed, 1, 'bert consumption callback triggered');
  is($bot->{scheduled}, 1, 'pending buffers scheduled after send');
  is($bot->_pending_raid, undef, 'pending raid cleared after completion');
  is($bot->{memory}{rows}[0]{response}, 'hello', 'conversation row stored');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'question', source_kind => 'conversation', warm_human => 1 },
      ],
    },
    replies => ['...', 'actual answer'],
  );

  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
    silent_name => 'Burt',
    allow_bert_non_substantive => 0,
  );

  is($bot->{sent}[0]{msg}, 'actual answer', 'warm-human non-substantive reply retries and sends substantive output');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'treb_bot: Find some theaters in Marseille.',
      channel => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'treb_bot: Find some theaters in Marseille.', source_kind => 'conversation', warm_human => 1 },
      ],
    },
    replies => ['', "mateu: I found Th\x{E9}\x{E2}tre du Gymnase, Th\x{E9}\x{E2}tre Toursky, and Th\x{E9}\x{E2}tre de l'Od\x{E9}on in Marseille."],
  );

  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
    silent_name => 'treb_bot',
    allow_bert_non_substantive => 0,
  );

  is(
    $bot->{sent}[0]{msg},
    "mateu: I found Th\x{E9}\x{E2}tre du Gymnase, Th\x{E9}\x{E2}tre Toursky, and Th\x{E9}\x{E2}tre de l'Od\x{E9}on in Marseille.",
    'warm-human empty reply retries and sends substantive output',
  );
  like(
    join("\n", @{$bot->{info}}),
    qr/Retrying empty output for warm human conversation lane/,
    'empty warm-human retry is logged',
  );
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'question', source_kind => 'conversation' },
      ],
    },
    replies => ['(shrug)'],
  );

  my $guard_calls = 0;
  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
    post_cleanup_guard => sub {
      my ($self, $channel, $answer) = @_;
      $guard_calls++;
      $self->_schedule_pending_buffers;
      return 1;
    },
  );

  is($guard_calls, 1, 'post-cleanup guard invoked once');
  is(scalar @{$bot->{sent}}, 0, 'guarded flow does not send message');
  is($bot->{scheduled}, 1, 'guard is responsible for scheduling pending buffers');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' },
      ],
    },
    replies => ['...'],
  );

  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
    allow_bert_non_substantive => 1,
  );

  is($bot->{sent}[0]{msg}, '...', 'bert lane allows borderline non-substantive output');
  like(join("\n", @{$bot->{info}}), qr/Allowing borderline non-substantive output/, 'bert lane allowance logged');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'question', source_kind => 'conversation' },
      ],
    },
    raider => undef,
    setup_replies => ['hello after setup'],
  );

  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
  );

  is($bot->{setup_calls}, 1, 'missing raider triggers setup retry');
  is($bot->{sent}[0]{msg}, 'hello after setup', 'setup retry provides usable raider response');
  is($bot->_pending_raid, undef, 'pending raid cleared after setup retry success');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'prompt',
      channel => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'question', source_kind => 'conversation' },
      ],
    },
    raider => undef,
    setup_fail => 'boom',
  );

  do_raid(
    self => $bot,
    max_line => 400,
    brainfreeze => ['*brainfreeze*'],
  );

  is($bot->{setup_calls}, 1, 'setup retry attempted when missing raider has no instance');
  is($bot->{sent}[0]{msg}, 'My brain is still booting. Try again in a moment.', 'fallback reply sent when raider remains unavailable');
  is($bot->_pending_raid, undef, 'pending raid cleared when raider is unavailable');
  is($bot->_processing, 0, 'processing flag reset when raider is unavailable');
  is($bot->{scheduled}, 1, 'pending buffers scheduled after missing raider fallback');
  like(join("\n", @{$bot->{errors}}), qr/Raider setup retry failed: boom/, 'setup retry failure is logged');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => 'treb_bot: Tell me about a castle in Marseille and who the architect was.',
      channel => '#mateu-test',
      messages => [
        { nick => 'mateu', channel => '#mateu-test', msg => 'treb_bot: Tell me about a castle in Marseille and who the architect was.', source_kind => 'conversation', warm_human => 1 },
      ],
    },
    replies => [{ die => 'Raider tool loop exceeded 13 iterations' }],
  );

  do_raid(
    self        => $bot,
    max_line    => 400,
    brainfreeze => ['*brainfreeze*'],
  );

  like(
    $bot->{sent}[0]{msg},
    qr/hit the tool-call limit/i,
    'tool-loop failure gets a truthful bounded fallback',
  );
  is($bot->{sent}[0]{channel}, '#mateu-test', 'tool-loop fallback stays in the triggering channel');
  unlike($bot->{sent}[0]{msg}, qr/castle|architect/i, 'tool-loop fallback does not invent request-specific facts');
  like(
    join("\n", @{$bot->{errors}}),
    qr/Raider error: Raider tool loop exceeded 13 iterations/,
    'tool-loop failure is still logged',
  );
}

{
  @POE::Kernel::delayed = ();

  my $bot = Local::RaidFlowBot->new(
    pending => {
      input    => 'prompt',
      channel  => '#mateu-test',
      messages => [
        { nick => 'mateu', channel => '#mateu-test', msg => 'hello', source_kind => 'conversation' },
      ],
    },
    replies => [{ die => '429 Too Many Requests: rate limit exceeded' }],
  );

  do_raid(
    self        => $bot,
    max_line    => 400,
    brainfreeze => ['*brainfreeze*'],
  );

  isnt($bot->_pending_raid, undef, '429: pending raid is retained');
  ok($bot->_rate_limit_wait > 0, '429: rate_limit_wait is increased');
  is($bot->{sent}[0]{msg}, '*brainfreeze*', '429: brainfreeze message sent on first rate-limit hit');
  is($bot->{sent}[0]{channel}, '#mateu-test', '429: notice stays in the triggering channel');
  is(scalar @POE::Kernel::delayed, 1, '429: exactly one retry delay is scheduled');
  is($POE::Kernel::delayed[0][0], '_retry_raid', '429: scheduled event is _retry_raid');
}

{
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input    => 'nested',
      channel  => '#ai',
      messages => [
        { nick => 'mateu', channel => '#ai', msg => 'hello', source_kind => 'conversation', warm_human => 1 },
      ],
    },
    replies => ['should-not-run'],
  );
  $bot->_raid_in_progress(1);

  do_raid(
    self        => $bot,
    max_line    => 400,
    brainfreeze => ['*brainfreeze*'],
  );

  like($bot->{sent}[0]{msg}, qr/nested thought/i, 'nested raid is refused with a recovery message');
  like(join("\n", @{$bot->{errors}}), qr/Refusing nested raid/, 'nested raid refusal is logged');
  is($bot->_pending_raid, undef, 'pending raid cleared on nested refusal');
  is($bot->_processing, 0, 'processing reset on nested refusal');
  is($bot->{scheduled}, 1, 'buffers rescheduled after nested refusal');
}

{
  my $long_answer = 'oalders: ' . ('Meaningful article text. ' x 30) . 'Done.';
  my $raider = Local::RaidFlowRaider->new(
    replies => [$long_answer, '**burt_bot state — condensed** internal profiles'],
  );
  my $bot = Local::RaidFlowBot->new(
    pending => {
      input => '<oalders> read this article', channel => '#ai',
      messages => [{nick => 'oalders', channel => '#ai', msg => 'read this article', source_kind => 'conversation'}],
    }, raider => $raider,
  );
  do_raid(self => $bot, max_line => 400, silent_name => 'Burt');
  is($bot->{sent}[0]{msg}, $long_answer, 'long answer goes to existing local IRC wrapper unchanged');
  is(scalar @{$raider->{replies}}, 1, 'no second raid that could rewrite an internal compaction summary');
  is($bot->memory->{rows}[0]{response}, $long_answer, 'stores the human-facing answer rather than internal state');
}

{
  no warnings 'redefine';
  my $clock = 1000;
  local *Bot::Runtime::RaidFlow::now = sub { $clock };
  local $ENV{BOT_RETRY_MAX_ATTEMPTS} = 2;
  local $ENV{BOT_RETRY_DEADLINE_SECONDS} = 180;
  local $ENV{BOT_REPLY_TTL_SECONDS} = 300;
  my $pending = sub { +{ input=>'prompt', channel=>'#other', messages=>[
    {nick=>'alice', msg=>'hi', channel=>'#other', source_kind=>'conversation'}] } };
  my $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>[
    {die=>'429 rate limit'}, {die=>'429 rate limit'}, {die=>'429 rate limit'}, 'unused']);
  @POE::Kernel::delayed = ();
  do_raid(self=>$bot);
  $clock += 70;
  do_raid(self=>$bot);
  $clock += 60;
  do_raid(self=>$bot);
  is($bot->_pending_raid, undef, 'repeated 429s exhaust finite retry budget');
  is($bot->_processing, 0, 'exhausted retries release shared processing flag');
  is($bot->_rate_limit_wait, 0, 'exhaustion clears backoff state for next request');
  is($bot->{scheduled}, 1, 'other buffered conversations are rescheduled');
  is(scalar @{$bot->{sent}}, 0, 'exhaustion does not send a stale answer');
  is(scalar @{$POE::Kernel::delayed[-1]}, 1, 'old retry timer cancelled');

  $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>[{die=>'429'}]);
  $bot->_pending_raid->{retry_deadline} = $clock + 60;
  do_raid(self=>$bot);
  is($bot->_pending_raid, undef, 'retry not scheduled beyond absolute deadline');

  $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>['unused']);
  $bot->_pending_raid->{expires_at} = $clock;
  do_raid(self=>$bot);
  is(scalar @{$bot->_raider->{replies}}, 1, 'expired request never calls model');
  is($bot->_processing, 0, 'preflight expiry releases queue');

  $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>[sub { $clock += 301; 'late answer' }]);
  do_raid(self=>$bot);
  is(scalar @{$bot->{sent}}, 0, 'answer generated after TTL is suppressed');
  is(scalar @{$bot->memory->{rows}}, 0, 'late answer not stored as a delivered response');
  is($bot->_processing, 0, 'late generation releases queue');

  $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>[{die=>'429'}, 'fresh answer']);
  do_raid(self=>$bot);
  $clock += 70;
  do_raid(self=>$bot);
  is($bot->{sent}[0]{msg}, 'fresh answer', 'successful bounded retry still replies');
  is($bot->{sent}[0]{channel}, '#other', 'successful retry retains originating channel');
  is($bot->_rate_limit_wait, 0, 'successful retry resets backoff');

  $bot = Local::RaidFlowBot->new(pending=>$pending->(), replies=>['', sub {
    is($bot->_processing, 1, 'warm-human repair holds processing lock until generation completes');
    $clock += 301;
    return 'late repair';
  }]);
  $bot->_pending_raid->{messages}[0]{warm_human} = 1;
  do_raid(self=>$bot);
  is(scalar @{$bot->{sent}}, 0, 'expired warm-human repair is suppressed');
  is($bot->_processing, 0, 'expired repair releases processing lock');
}

{
  my $pending={channel=>'#ai',expires_at=>time-1,coding_task=>1,
    coding_last_result=>'repo_run: failed (job saved); exit 1',messages=>[]};
  my $bot=Local::RaidFlowBot->new(pending=>$pending,replies=>[]);
  do_raid(self=>$bot);
  like($bot->{sent}[0]{msg},qr/Coding task stopped:.*failed.*not continuing/,
    'expired coding task reports failure and explicitly stops');
  ok(!$bot->_pending_raid,'expired coding task released');
}

{
  no warnings qw(redefine once);
  local *Local::RaidFlowBot::_bot_name_slug=sub {'burt'};
  local *Local::RaidFlowBot::get_nickname=sub {'burt_bot'};
  local *Local::RaidFlowBot::_is_human_nick=sub {1};
  local $ENV{BURT_WORKBENCH_SOCKET}='/test/socket';
  local $ENV{IRC_SERVER}='irc.perl.org';
  my $clock=time;
  local *Bot::Runtime::RaidFlow::now=sub {$clock};
  my $pending={channel=>'#ai',expires_at=>$clock+100,input=>'ordinary chat',messages=>[
    {nick=>'mateu',msg=>'burt_bot: are you in debug mode?',source_kind=>'conversation',channel=>'#ai'}]};
  my @broker;
  no warnings 'redefine';
  local *Bot::Runtime::Workbench::broker_call=sub { push @broker, $_[0]; return '{}'; };
  my $bot=Local::RaidFlowBot->new(pending=>$pending,replies=>['No, just chatting.']);
  do_raid(self=>$bot);
  ok(!$pending->{coding_task}, 'chat-only raid does not admit a coding task');
  is($pending->{expires_at}, $clock + 100, 'chat-only raid does not extend the conversational TTL');
  is(scalar(@broker), 0, 'chat-only raid sends no Workbench lifecycle or checkpoint traffic');
  unlike(join("\n", map { $_->{msg} } @{$bot->{sent}}), qr/Started coding task/, 'chat-only raid sends no coding start notice');
  is($bot->{sent}[-1]{msg}, 'No, just chatting.', 'chat-only raid still replies normally');
  ok(!$bot->_processing,'chat lane released after final answer');
}

# Publication uncertainty must reach IRC even when the model cannot report it.
for my $ending ('error','silent') {
  my $pending={channel=>'#ai',expires_at=>time+100,coding_task=>1,
    input=>'publish tested bundle',messages=>[]};
  my $bot;
  $bot=Local::RaidFlowBot->new(pending=>$pending,replies=>[sub {
    Bot::Runtime::Workbench::report_result($bot,'publish',
      '{"error":"repository submission failed or response lost; operator reconciliation required; do not retry"}');
    die "model failed after publication\n" if $ending eq 'error';
    return '__SILENT__';
  }]);
  do_raid(self=>$bot);
  like($bot->{sent}[0]{msg},qr/public write may already have succeeded.*operator reconciliation.*do not retry/,
    "publication warning delivered independently before model $ending");
  ok(!$bot->_pending_raid,"publication task released after model $ending");
  like($bot->{sent}[-1]{msg},qr/operator reconciliation.*do not retry/,
    'model failure fallback preserves publication uncertainty') if $ending eq 'error';
}

# Lifecycle IPC reconciles actual jobs after pending cleanup and loop exhaustion.
for my $ending (qw(error silent empty deadline report)) {
  no warnings 'redefine';
  my @status;
  local *Bot::Runtime::Workbench::broker_call=sub {
    push @status,$_[0]; return '{"jobs":[]}';
  };
  my $pending={channel=>'#mateu-test',expires_at=>time+100,coding_task=>1,
    coding_scope=>'e'x64,input=>'code',messages=>[]};
  $pending->{expires_at}=time-1 if $ending eq 'deadline';
  my $reply=$ending eq 'error' ? {die=>'tool loop exceeded'}
    : $ending eq 'silent' ? '__SILENT__' : $ending eq 'empty' ? '' : 'Completed report.';
  my $bot=Local::RaidFlowBot->new(pending=>$pending,replies=>[$reply]);
  do_raid(self=>$bot);
  my ($lifecycle)=grep { $_->{action} eq 'task_status' } reverse @status;
  is($lifecycle->{scope},'e'x64,"$ending retains admitted scope after cleanup");
  is($lifecycle->{phase},$ending eq 'report' ? 'reported' : 'stopped',"$ending persists lifecycle");
  is($lifecycle->{reason},$ending eq 'report' ? 'final_report' : $ending eq 'error' ? 'iteration_limit'
    : $ending eq 'deadline' ? 'deadline' : 'no_report',"$ending persists safe reason");
  like($bot->{sent}[-1]{msg},qr/No project bundle was saved/,
    "$ending zero-job notice is truthful") unless $ending eq 'report';
}

{
  my $pending={channel=>'#ai',expires_at=>time+100,coding_task=>1,
    input=>'code',messages=>[{nick=>'mateu',channel=>'#ai',msg=>'run tests',source_kind=>'conversation'}]};
  my $bot=Local::RaidFlowBot->new(pending=>$pending,replies=>['Tests passed.']);
  do_raid(self=>$bot);
  like($bot->{sent}[-1]{msg},qr/^Tests passed\.\n\[verified: tests: no runs recorded/,'prose gets authoritative status before delivery');
  like($bot->{memory}{rows}[0]{response},qr/\[verified: tests: no runs recorded/,'stored history includes authoritative status');
  unlike($bot->{memory}{rows}[0]{response},qr/^Tests passed\.$/,'bare prose is never stored without status');
}

# #118: a reply that needs a mojibake repair is sent repaired and logged once,
# naming only the tools called in its own turn.
subtest '118/AC-6, AC-7: repair log names this turn\'s tools' => sub {
  my $pending = sub { { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation' }] } };
  my $garbled = "It exists because \x{F0}\x{9F}\x{A5}\x{92} Cucumber";
  my $bot;
  $bot = Local::RaidFlowBot->new(
    pending => $pending->(),
    replies => [
      # Two tools, one of them twice, as the wrapped MCP tools record them.
      sub { push @{ $bot->{_turn_tool_names} }, qw(unicode_lookup search_web unicode_lookup); $garbled },
      $garbled,
      'All clean here.',
    ],
  );
  $bot->{_turn_tool_names} = ['stale_tool'];    # a call between turns
  my $repair_lines = sub { [ grep { /^Cleanup\[repair_mojibake\]/ } @{ $bot->{info} } ] };

  do_raid(self => $bot);
  is($bot->{sent}[-1]{msg}, "It exists because \x{1F952} Cucumber", 'the garbled emoji is repaired before sending');
  is_deeply($repair_lines->(), [
    'Cleanup[repair_mojibake] repaired 1 sequence (UTF-8 read as Latin-1): U+00F0 U+009F U+00A5 U+0092 -> U+1F952'
      . ' | tools this turn: unicode_lookup, search_web',
  ], 'one line naming the sequence and only this turn\'s tools');
  unlike(join('', @{ $repair_lines->() }), qr/[\x{80}-\x{9F}]/, 'the log line holds no C1 control');

  $bot->{info} = [];
  $bot->_pending_raid($pending->());
  do_raid(self => $bot);
  like($repair_lines->()->[0] // '', qr/\| tools this turn: none\z/, 'a later turn without tool calls names none');

  $bot->{info} = [];
  $bot->_pending_raid($pending->());
  do_raid(self => $bot);
  is($bot->{sent}[-1]{msg}, 'All clean here.', 'a clean reply goes out as it was');
  is_deeply($repair_lines->(), [], 'and logs no repair');
};

subtest '118/AC-13: a retry after a rate limit keeps the earlier attempt\'s tools' => sub {
  my $bot;
  $bot = Local::RaidFlowBot->new(
    pending => { input => 'prompt', channel => '#ai',
      messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation' }] },
    replies => [
      sub { push @{ $bot->{_turn_tool_names} }, 'search_web'; die "429 rate limit\n" },
      "It exists because \x{F0}\x{9F}\x{A5}\x{92} Cucumber",
    ],
  );
  do_raid(self => $bot);
  ok($bot->_pending_raid, 'the rate-limited turn is still pending');
  do_raid(self => $bot);    # what the scheduled _retry_raid does
  my @lines = grep { /^Cleanup\[repair_mojibake\]/ } @{ $bot->{info} };
  is(scalar @lines, 1, 'one repair line');
  like($lines[0] // '', qr/\| tools this turn: search_web\z/, 'naming the tool the first attempt called');
};

# #123: with the production cleanup, a reply is judged after its silence-marker
# lines are stripped, so a real answer next to one is sent.
{
  package Local::RealCleanupRaidFlowBot;
  our @ISA = ('Local::RaidFlowBot');
  sub _clean_text_for_irc { my ($self, $text, $repairs) = @_; return Bot::OutputCleanup::clean_text_for_irc($text, $repairs) }
  sub _is_non_substantive_output {
    my ($self, $text) = @_;
    push @{ $self->{classified} }, $text;    # what reached the non-substantive check
    return Bot::OutputCleanup::is_non_substantive_output($text);
  }
}

subtest '123/AC-3: an answer next to a marker line is sent' => sub {
  require Bot::OutputCleanup;
  my $pending = sub { { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation' }] } };
  my $sent = sub {
    my $bot = Local::RealCleanupRaidFlowBot->new(pending => $pending->(), replies => [shift]);
    do_raid(self => $bot);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($sent->("no output\nHere is the answer."), ['Here is the answer.'], 'no output, then an answer');
  is_deeply($sent->("I'll stay quiet.\nHere is the answer."), ['Here is the answer.'], "I'll stay quiet, then an answer");
  my $bot = Local::RealCleanupRaidFlowBot->new(pending => $pending->(), replies => ["I'll stay quiet.\n*sits quietly*"]);
  do_raid(self => $bot);
  is_deeply($bot->{sent}, [], 'narration next to a marker is still not sent');
  is($bot->{classified}[0], '*sits quietly*', 'it reached the non-substantive check without the marker');
  ok((grep { $_ eq 'Suppressing non-substantive output' } @{ $bot->{info} }), 'and was suppressed there');
};

# #123: in a warm conversation, narration (with or without a marker) is retried
# through the non-substantive path; that retry passes the same guard as any answer.
subtest '123/AC-7: a retry after non-substantive output passes the post-cleanup guard' => sub {
  my $warm = sub { { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', warm_human => 1 }] } };
  # Like Burt's repeated-parenthetical guard: refuse a parenthetical equal to the last reply.
  my $guard = sub { my ($bot, $channel, $answer) = @_; return ($answer =~ /^\(.*\)\z/s && $answer eq $bot->{last_response}) ? 1 : 0 };
  my $run = sub {
    my ($first, $retry) = @_;
    my $bot = Local::RealCleanupRaidFlowBot->new(pending => $warm->(), replies => [$first, $retry]);
    $bot->{last_response} = '(The cache is cold.)';
    do_raid(self => $bot, post_cleanup_guard => $guard);
    return $bot;
  };
  for my $first ("I'll stay quiet.\n*sits quietly*", '*sits quietly*') {
    my $bot = $run->($first, '(The cache is cold.)');
    (my $shown = $first) =~ s/\n/ \/ /g;
    ok((grep { /Retrying non-substantive output/ } @{ $bot->{info} }), "retried: $shown");
    is_deeply($bot->{sent}, [], 'a retry repeating the last reply is held back');
  }
  is_deeply([map { $_->{msg} } @{ $run->('*sits quietly*', '(The cache is warm now.)')->{sent} }], ['(The cache is warm now.)'],
    'a retry the guard accepts still goes out');
};

# #129: marker lines with the bot's own nick or an indent are stripped, in the
# bot's own lanes, and what remains passes the post-cleanup guard as usual.
{
  package Local::NickedCleanupRaidFlowBot;
  our @ISA = ('Local::RealCleanupRaidFlowBot');
  sub get_nickname { return $_[0]{nick} // 'burt_bot' }
}

subtest '129/AC-3: nick and indented markers through do_raid' => sub {
  my $answer = 'Here is the answer.';
  my $repeat = "(still respecting it)\n  (still respecting it)";
  my $from_human = sub { my %extra = @_; { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', %extra }] } };
  my $burt = sub {
    my ($reply, %args) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(pending => $from_human->(%{ $args{msg} || {} }), replies => [$reply, 'Retry answer.']);
    do_raid(self => $bot, $args{guard} ? (post_cleanup_guard => $args{guard}) : ());
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($burt->("burt_bot: no output\n$answer"), [$answer], 'Burt: own-nick marker, then an answer');
  is_deeply($burt->("$repeat\n$answer"), [$answer], 'Burt: indented repeated marker, then an answer');

  # A Treb-like bot in its bot-to-bot lane, which lets borderline output through.
  my $treb = sub {
    my ($reply) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(
      pending => { input => 'prompt', channel => '#ai',
        messages => [{ nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' }] },
      replies => [$reply],
    );
    $bot->{nick} = 'treb_bot';
    do_raid(self => $bot, allow_bert_non_substantive => 1);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($treb->("treb_bot: no output\n$answer"), [$answer], 'treb_bot: own-nick marker, then an answer');
  is_deeply($treb->($repeat), [], 'treb_bot: the repeated marker alone is not sent');

  # Burt's guard (stand-in): refuse a parenthetical repeating his last reply.
  for my $warm (0, 1) {
    my @checked;
    my $guard = sub { my (undef, undef, $text) = @_; push @checked, $text; return $text eq '(The cache is cold.)' ? 1 : 0 };
    my $sent = $burt->("burt_bot: no output\n(The cache is cold.)", guard => $guard, msg => { warm_human => $warm });
    my $lane = $warm ? 'warm' : 'ordinary';
    is_deeply($sent, [], "$lane lane: a repeated parenthetical after a nick marker is not sent");
    is_deeply(\@checked, ['(The cache is cold.)'], "$lane lane: because the guard refused it");
  }
};

# #132: a leaked reason with the bot's own nick goes with the marker through
# do_raid, for the bot whose nick it is, and Burt's guard then sees the rest.
subtest '132/AC-3: own-nick reasons through do_raid' => sub {
  my $answer = 'Here is the answer.';
  my $reason = 'Reason: not addressed.';
  my $from_human = sub { my %extra = @_; { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', %extra }] } };
  my $burt = sub {
    my ($reply, %args) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(pending => $from_human->(%{ $args{msg} || {} }), replies => [$reply, 'Retry answer.']);
    do_raid(self => $bot, $args{guard} ? (post_cleanup_guard => $args{guard}) : ());
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($burt->("no output\nburt_bot: $reason\n$answer"), [$answer], 'Burt: only the answer is sent');

  # A Treb-like bot in its bot-to-bot lane.
  my $treb = sub {
    my ($reply) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(
      pending => { input => 'prompt', channel => '#ai',
        messages => [{ nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' }] },
      replies => [$reply],
    );
    $bot->{nick} = 'treb_bot';
    do_raid(self => $bot, allow_bert_non_substantive => 1);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($treb->("no output\ntreb_bot: $reason\n$answer"), [$answer], "treb_bot: its own nick's reason goes");
  is_deeply($treb->("no output\nburt_bot: $reason\n$answer"), ["burt_bot: $reason\n$answer"], "treb_bot: another bot's nick is kept");

  # Burt's guard (stand-in): refuse a parenthetical repeating his last reply.
  for my $warm (0, 1) {
    my @checked;
    my $guard = sub { my (undef, undef, $text) = @_; push @checked, $text; return $text eq '(The cache is cold.)' ? 1 : 0 };
    my $sent = $burt->("no output\nburt_bot: $reason\n(The cache is cold.)", guard => $guard, msg => { warm_human => $warm });
    my $lane = $warm ? 'warm' : 'ordinary';
    is_deeply($sent, [], "$lane lane: a repeated parenthetical behind an own-nick reason is not sent");
    is_deeply(\@checked, ['(The cache is cold.)'], "$lane lane: because the guard refused it");
  }
};

subtest '137/AC-3: a reason beside a printed stay_silent line through do_raid' => sub {
  my $answer = 'Here is the answer.';
  my $reason = 'Reason: not addressed.';
  my $from_human = sub { my %extra = @_; { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', %extra }] } };
  my $burt = sub {
    my ($reply, %args) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(pending => $from_human->(%{ $args{msg} || {} }), replies => [$reply, 'Retry answer.']);
    do_raid(self => $bot, $args{guard} ? (post_cleanup_guard => $args{guard}) : ());
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($burt->("stay_silent\n$reason\n$answer"), [$answer], 'Burt: only the answer is sent');

  my $treb = sub {
    my ($reply) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(
      pending => { input => 'prompt', channel => '#ai',
        messages => [{ nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' }] },
      replies => [$reply],
    );
    $bot->{nick} = 'treb_bot';
    do_raid(self => $bot, allow_bert_non_substantive => 1);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($treb->("treb_bot: stay_silent\n$reason\n$answer"), [$answer], "treb_bot: its own nick's tool line and the reason go");
  is_deeply($treb->("burt_bot: stay_silent\n$reason\n$answer"), ["burt_bot: stay_silent\n$reason\n$answer"], "treb_bot: another bot's nick is kept");

  # Burt's guard (stand-in): refuse a parenthetical repeating his last reply.
  for my $warm (0, 1) {
    my @checked;
    my $guard = sub { my (undef, undef, $text) = @_; push @checked, $text; return $text eq '(The cache is cold.)' ? 1 : 0 };
    my $sent = $burt->("stay_silent\n$reason\n(The cache is cold.)", guard => $guard, msg => { warm_human => $warm });
    my $lane = $warm ? 'warm' : 'ordinary';
    is_deeply($sent, [], "$lane lane: a repeated parenthetical after a stay_silent reason is not sent");
    is_deeply(\@checked, ['(The cache is cold.)'], "$lane lane: because the guard refused it");
  }
};

subtest '136/AC-3: an answer after a reasoning block through do_raid' => sub {
  my $answer = 'Here is the answer.';
  my $from_human = sub { my %extra = @_; { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', %extra }] } };
  my $burt = sub {
    my ($reply, %args) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(pending => $from_human->(%{ $args{msg} || {} }), replies => [$reply, 'Retry answer.']);
    do_raid(self => $bot);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  for my $warm (0, 1) {
    my $lane = $warm ? 'warm' : 'ordinary';
    is_deeply($burt->("no output\nburt_bot: Reason: not addressed. <think>x</think>\n$answer", msg => { warm_human => $warm }), [$answer],
      "$lane lane: the answer after a reason line ending in a block is sent");
    is_deeply($burt->("$answer <think>x</think>\nI'll stay quiet.", msg => { warm_human => $warm }), [$answer],
      "$lane lane: a marker line after an answer ending in a block goes alone");
  }
};

subtest '138/AC-3: a leaked reason behind the own nick, with no marker, through do_raid' => sub {
  my $answer = 'Here is the answer.';
  my $reason = 'Reason: not addressed.';
  my $from_human = sub { my %extra = @_; { input => 'prompt', channel => '#ai',
    messages => [{ nick => 'mateu', channel => '#ai', msg => 'what is it?', source_kind => 'conversation', %extra }] } };
  my $burt = sub {
    my ($reply, %args) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(pending => $from_human->(%{ $args{msg} || {} }), replies => [$reply, 'Retry answer.']);
    do_raid(self => $bot);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($burt->("burt_bot: $reason\n$answer"), [], 'Burt: nothing is sent');
  is_deeply($burt->("burt_bot: $reason\n$answer", msg => { warm_human => 1 }), ['Retry answer.'], 'warm lane: the empty-output retry answers');

  my $treb = sub {
    my ($reply) = @_;
    my $bot = Local::NickedCleanupRaidFlowBot->new(
      pending => { input => 'prompt', channel => '#ai',
        messages => [{ nick => 'burt_bot', channel => '#ai', msg => 'ping', source_kind => 'bert_conversation' }] },
      replies => [$reply],
    );
    $bot->{nick} = 'treb_bot';
    do_raid(self => $bot, allow_bert_non_substantive => 1);
    return [map { $_->{msg} } @{ $bot->{sent} }];
  };
  is_deeply($treb->("treb_bot: $reason\n$answer"), [], "treb_bot: its own nick's reason drops the reply");
  is_deeply($treb->("burt_bot: $reason\n$answer"), ["burt_bot: $reason\n$answer"], "treb_bot: another bot's nick is kept");
};

done_testing;
