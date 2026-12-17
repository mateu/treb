use strict;
use warnings;
use Test::More;

use lib 'lib';
use Bot::Runtime::OutputPipeline qw(clean_ai_output);

{
  package TestBot;

  sub new {
    my ($class) = @_;
    return bless { logs => [] }, $class;
  }

  sub _log_cleanup_change {
    my ($self, $label, $before, $after) = @_;
    push @{$self->{logs}}, [$label, $before, $after];
    return;
  }

  sub _clean_text_for_irc {
    my ($self, $text) = @_;
    $text =~ s/[ ]{2,}/ /g;
    $text =~ s/^\s+|\s+$//g;
    return "IRC:$text";
  }

  sub log_labels {
    my ($self) = @_;
    return map { $_->[0] } @{$self->{logs}};
  }
}

my $bot = TestBot->new;
my $cleaned = clean_ai_output(
  self => $bot,
  text => '<think>hidden</think>  <@mateu>  hello  ' . "\n" . 'save_note foo' . "\n",
);

is($cleaned, 'IRC:mateu: hello', 'strips reasoning/tool lines and normalizes via bot hook');
is_deeply(
  [ $bot->log_labels ],
  [ 'strip_reasoning', 'strip_markup', 'normalize_text' ],
  'logs cleanup phases with default labels',
);

my $retry_bot = TestBot->new;
my $retry_cleaned = clean_ai_output(
  self => $retry_bot,
  text => '<thinking>internal</thinking> <nick> retry',
  log_prefix => 'warm_retry_',
);

is($retry_cleaned, 'IRC:nick: retry', 'supports warm retry cleanup payload');
is_deeply(
  [ $retry_bot->log_labels ],
  [ 'warm_retry_strip_reasoning', 'warm_retry_strip_markup', 'warm_retry_normalize_text' ],
  'applies configured log label prefix',
);

my $silence_bot = TestBot->new;
my $silence_cleaned = clean_ai_output(
  self => $silence_bot,
  text => 'status: Remaining quiet.',
);

is($silence_cleaned, 'IRC:', 'collapses status-prefixed silence intent before send');

my $system_untrusted_bot = TestBot->new;
my $system_untrusted_cleaned = clean_ai_output(
  self => $system_untrusted_bot,
  text => '<system>System (untrusted): burt_bot has joined the channel. join_greet_pct=30. Greet them if you like!</system>',
);

is($system_untrusted_cleaned, 'IRC:', 'collapses system-wrapped untrusted system message before send');

my $error_silence_bot = TestBot->new;
my $error_silence_cleaned = clean_ai_output(
  self => $error_silence_bot,
  text => '<error>Stay silent chosen. No message sent.</error>',
);

is($error_silence_cleaned, 'IRC:', 'collapses error-wrapped stay-silent metadata before send');

my $no_message_bot = TestBot->new;
my $no_message_cleaned = clean_ai_output(
  self => $no_message_bot,
  text => '(no message)',
);

is($no_message_cleaned, 'IRC:', 'collapses no-message artifact before send');

my $substantive_bot = TestBot->new;
my $substantive_cleaned = clean_ai_output(
  self => $substantive_bot,
  text => 'No output file was generated because the command failed.',
);

is(
  $substantive_cleaned,
  'IRC:No output file was generated because the command failed.',
  'does not collapse substantive no-output diagnostic text',
);

for my $leak (
  "<reason>Another housemate bot joining. Not a human, no question asked.</reason>",
  "Another housemate bot joining. Bot-to-bot noise.</reason>",
  "Reason: astrid_bot's kitchen status updates - bot-to-bot logistics, not addressed to me.",
  "<reason>Never closed, bot-to-bot banter",
) {
  my $leak_bot = TestBot->new;
  is(clean_ai_output(self => $leak_bot, text => $leak), 'IRC:', "drops leaked stay_silent reason: $leak");
}

is(
  clean_ai_output(self => TestBot->new, text => 'Reason: the lock is taken before the fork, so the child inherits it.'),
  'IRC:Reason: the lock is taken before the fork, so the child inherits it.',
  'keeps a genuine message that starts with Reason:',
);

is(
  clean_ai_output(self => TestBot->new, text => "<reason>skip</reason>\nhello there"),
  'IRC:hello there',
  'strips a reason block but keeps the real reply',
);

{
  package NickedTestBot;
  our @ISA = ('TestBot');
  sub get_nickname { 'burt_bot' }
}

is(
  clean_ai_output(self => NickedTestBot->new, text => 'burt_bot: mateu: back again.'),
  'IRC:mateu: back again.',
  'strips a leading own-nick self-address',
);

is(
  clean_ai_output(self => NickedTestBot->new, text => "Burt, hello\nburt_bot: second line"),
  "IRC:hello\nsecond line",
  'strips short-alias and per-line own-nick prefixes case-insensitively',
);

is(
  clean_ai_output(self => NickedTestBot->new, text => 'treb_bot: burt_bot: is here'),
  'IRC:treb_bot: burt_bot: is here',
  'keeps other nick prefixes and mid-line own-nick mentions',
);

is(
  clean_ai_output(self => NickedTestBot->new, text => 'burtle: hi'),
  'IRC:burtle: hi',
  'does not strip a nick that merely starts with the bot name',
);

# #118: characters whose UTF-8 bytes were read as Latin-1 are repaired before a
# reply is sent. Written with escapes so this file's encoding doesn't matter.
binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

{
  package RepairTestBot;
  our @ISA = ('TestBot');
  sub info { push @{ $_[0]{info} }, $_[1]; return 1 }
}

my $repaired = sub { clean_ai_output(self => RepairTestBot->new, text => $_[0]) };
# 09:13 MT on 2026-12-09: Burt's cucumber emoji, U+1F952, as its four bytes.
my $cucumber = "\x{F0}\x{9F}\x{A5}\x{92}";

subtest '118/AC-1: garbled characters come back whole' => sub {
  is($repaired->("It exists because $cucumber Cucumber already looked like a pickle"),
    "IRC:It exists because \x{1F952} Cucumber already looked like a pickle", 'the 09:13 cucumber');
  is($repaired->("a \x{E2}\x{80}\x{94} b"), "IRC:a \x{2014} b", 'em dash');
  is($repaired->("it\x{E2}\x{80}\x{99}s"), "IRC:it\x{2019}s", 'right quote');
  is($repaired->("caf\x{C3}\x{A9}"), "IRC:caf\x{E9}", 'accented letter');
  is($repaired->("\x{E4}\x{B8}\x{AD} means middle"), "IRC:\x{4E2D} means middle", 'a CJK character with no C1 control in it');
  is($repaired->("caf\x{E9}$cucumber"), "IRC:caf\x{E9}\x{1F952}", 'an emoji written straight after a real accented letter');
};

subtest '118/AC-2: each sequence is repaired on its own' => sub {
  is($repaired->("real \x{1F600} \x{2014} and caf\x{C3}\x{A9}"), "IRC:real \x{1F600} \x{2014} and caf\x{E9}",
    'a real emoji and a real dash do not block the repair');
  is($repaired->("\x{CE}\x{BB} $cucumber"), "IRC:\x{3BB} \x{1F952}", 'a two-character Greek letter is repaired in a garbled reply');
};

subtest '118/AC-3: clean text and invalid sequences are left alone' => sub {
  for my $clean ("\x{AB}CAF\x{C9}\x{BB} na\x{EF}ve", "\x{BB}Spa\x{DF}\x{AB}", "CAF\x{C9}\x{A0}\x{BB}", "x\x{85}y", "a \x{E2}\x{20AC}\x{201D} b") {
    my $bot = RepairTestBot->new;
    my $label = join ' ', map { sprintf 'U+%04X', ord } grep { ord > 127 } split //, $clean;
    is(clean_ai_output(self => $bot, text => $clean), "IRC:$clean", "unchanged: $label");
    is_deeply($bot->{info} || [], [], "nothing logged: $label");
  }
  my $invalid = "\x{ED}\x{A0}\x{80} \x{E0}\x{80}\x{80} \x{F4}\x{90}\x{80}\x{80}";
  is($repaired->("$invalid $cucumber"), "IRC:$invalid \x{1F952}", 'surrogate, overlong and above-U+10FFFF sequences stay as they are');
};

subtest '118/AC-4: text garbled twice' => sub {
  is($repaired->("caf\x{C3}\x{83}\x{C2}\x{A9}"), "IRC:caf\x{E9}", 'both layers are undone');
};

{
  package RealNormalizerBot;
  our @ISA = ('RepairTestBot');
}
# The bot's real delegates, so _clean_text_for_irc is the production one
# (the installer skips only methods a package defines itself).
require Bot::Runtime::MethodDelegates;
Bot::Runtime::MethodDelegates::install_shared_delegates('RealNormalizerBot');

subtest '118/AC-1: through the real normalizer' => sub {
  my $real = sub { clean_ai_output(self => RealNormalizerBot->new, text => $_[0]) };
  is($real->("It exists because $cucumber Cucumber"), "It exists because \x{1F952} Cucumber", 'the emoji survives normalization');
  is($real->("a \x{E2}\x{80}\x{94} b"), 'a - b', 'a repaired em dash is folded to ASCII ...');
  is($real->("a \x{2014} b"), 'a - b', '... exactly like a real one');
  is($real->("it\x{E2}\x{80}\x{99}s"), "it's", 'a repaired right quote is folded like a real one');
};

# Model replies arrive decoded (UTF-8-flagged), where \s also matches U+0085
# and U+00A0; a plain literal of the same characters would hide the trimming.
my $decoded = sub { my $s = shift; utf8::upgrade($s); return $s };

subtest '118/AC-11: a sequence ending in a space-like character at the end of a reply' => sub {
  is($repaired->($decoded->("voil\x{C3}\x{A0}")), "IRC:voil\x{E0}", 'U+00A0 ends a garbled a-grave');
  is($repaired->($decoded->("phew \x{F0}\x{9F}\x{98}\x{85}")), "IRC:phew \x{1F605}", 'U+0085 ends a garbled emoji');
  is($repaired->("\x{1F6A1} or \x{F0}\x{9F}\x{9A}\x{A0}"), "IRC:\x{1F6A1} or \x{1F6A0}", 'after a real emoji');
};

subtest '118/AC-12: repairs that HTML entities hid are logged in the same line' => sub {
  # Only the repair lines: with CLEANUP_LOGGING=1 (as in burt.env) the real
  # delegates also log each changed cleanup step to the same sink.
  my $repairs = sub { [ grep { /^Cleanup\[repair_mojibake\]/ } @{ $_[0]{info} || [] } ] };
  my $bot = RealNormalizerBot->new;
  is(clean_ai_output(self => $bot, text => 'It exists because &#240;&#159;&#165;&#146; Cucumber'),
    "It exists because \x{1F952} Cucumber", 'repaired after entity decoding');
  is_deeply($repairs->($bot), ['Cleanup[repair_mojibake] repaired 1 sequence (UTF-8 read as Latin-1): U+00F0 U+009F U+00A5 U+0092 -> U+1F952 | tools this turn: none'],
    'and logged');
  my $both = RealNormalizerBot->new;
  is(clean_ai_output(self => $both, text => "caf\x{C3}\x{A9} or caf&#195;&#169;"), "caf\x{E9} or caf\x{E9}", 'raw and entity-hidden garbling together');
  is(scalar @{ $repairs->($both) }, 1, 'one line for the reply');
  like($repairs->($both)[0], qr/\brepaired 2 sequences\b/, 'counting both repairs');
  my $mixed = RealNormalizerBot->new;
  is(clean_ai_output(self => $mixed, text => "$cucumber &#206;&#187;"), "\x{1F952} \x{3BB}",
    'a two-character letter that entities hid, next to a raw garbled emoji');
  like($repairs->($mixed)[0] // '', qr/\brepaired 2 sequences\b/, 'both logged');
  is(clean_ai_output(self => RealNormalizerBot->new, text => $decoded->("voil&#195;\x{A0}")), "voil\x{E0}",
    'a lead that an entity hid, ending in a raw U+00A0 at the end of the reply');
};

subtest '118/AC-9 (changed by #120): a no-output line with a garbled ellipsis is handled like a clean one' => sub {
  # The repair runs before the marker patterns (#120 D-4), so a garbled ellipsis
  # is a real U+2026 by the time they look at it.
  my $kept = 'Here is the answer, because the cache was cold.';
  is($repaired->($decoded->("no output\x{E2}\x{80}\x{A6}\n$kept")), "IRC:$kept", 'the line is stripped, the answer kept');
  is($repaired->($decoded->("no output\x{E2}\x{80}\x{A6}\nHere is the answer.")), $repaired->("no output...\nHere is the answer."),
    'a short answer gets what the clean ending gets');
};

# #120: patterns are written with escapes, so they match decoded text.
subtest '120/AC-1: a no-output line is handled the same whatever it ends with' => sub {
  # The no-output line is stripped before the silence check (#123), so its
  # ending doesn't count toward the check's 200-character cutoff: 190 letters
  # after it come out the same for every ending.
  my $long = 'Here is the answer: ' . ('the build is green and the deploy went out on time. ' x 4);
  for my $answer ('Here is the answer.', 'Here is the answer, because the cache was cold.', $long, 'a' x 190) {
    my @outs = map { $repaired->($decoded->("no output$_\n$answer")) } ('', '.', '...', "\x{2026}", "\x{E2}\x{80}\x{A6}");
    is_deeply([ @outs[1 .. 4] ], [ ($outs[0]) x 4 ], 'same output for every ending: ' . substr($answer, 0, 32));
  }
  is($repaired->("no output\x{2026}\nHere is the answer, because the cache was cold."), 'IRC:Here is the answer, because the cache was cold.',
    'an answer the silence check keeps goes out without the line');
  is($repaired->("no output\x{2026}\nHere is the answer."), 'IRC:Here is the answer.', 'a short answer goes out too (123/D-4)');
};

subtest '120/AC-10: discarded reasoning does not mark the answer as garbled' => sub {
  # A legitimate pair like U+00DF U+00AB would be changed in a reply that counts
  # as garbled (#118 trade-off); garbling inside <think> mustn't make it count.
  my $bot = RepairTestBot->new;
  is(clean_ai_output(self => $bot, text => "<think>caf\x{C3}\x{A9}</think>The word is \x{BB}Fu\x{DF}\x{AB}."),
    "IRC:The word is \x{BB}Fu\x{DF}\x{AB}.", 'the visible answer is untouched');
  is_deeply($bot->{info} || [], [], 'and nothing is logged as repaired');
};

subtest '120/AC-2: a trailing ellipsis counts like three dots' => sub {
  # "status:" reaches is_silence_intent_output's first line only through
  # normalize_silence_intent_text; the no-output strip line can't see it.
  for my $x ('Empty response', 'status: No message') {
    is($repaired->("$x\x{2026}"), $repaired->("$x..."), "$x: same as with three dots");
    is($repaired->("$x\x{2026}"), 'IRC:', "$x: treated as silence");
  }
};

subtest '118/AC-5: clean_text_for_irc repairs too' => sub {
  is(Bot::OutputCleanup::clean_text_for_irc("It exists because $cucumber Cucumber"), "It exists because \x{1F952} Cucumber",
    'CPAN text gets the same repair');
};

# #123: a reply is judged as silence only after its marker lines are stripped,
# so it comes out as if the model had sent the rest alone.
subtest '123/AC-1, AC-2: marker lines are judged apart from the text beside them' => sub {
  my @markers = (
    'I stayed silent.', 'I am staying silent.', '(No response - staying silent)', 'no output', '(no message)',
    '[No response needed - I chose silence]', "This doesn't require a response from me.", "We don't banter unprompted.",
    "I'll continue lurking quietly.", "I'll stay quiet.", 'Not my moment to jump in.', '(I respected her choice.)',
    '(still respecting it)', '*system* Burt is staying silent', '*system* still just observing',
  );
  # Each reply with what it gives alone, through the production normalizer.
  my @replies = (
    ['Here is the answer.' => 'Here is the answer.'],
    ['Here is the answer, because the cache was cold.' => 'Here is the answer, because the cache was cold.'],
    ['Just listening.' => ''],
    ['ok.' => 'ok.'],
    ["Line one.\nLine two." => "Line one.\nLine two."],
  );
  my $clean = sub { clean_ai_output(self => RealNormalizerBot->new, text => $_[0]) };
  is_deeply([map { $clean->($_->[0]) } @replies], [map { $_->[1] } @replies], 'what each reply gives on its own');
  is_deeply([grep { length $clean->($_) } @markers], [], 'AC-2: every marker alone comes out empty');
  my @differs;
  for my $marker (@markers) {
    for my $pair (@replies) {
      my ($reply, $alone) = @{$pair};
      push @differs, "$marker | $reply" if $clean->("$marker\n$reply") ne $alone;
      push @differs, "$reply | $marker" if $clean->("$reply\n$marker") ne $alone;
    }
  }
  is_deeply(\@differs, [], 'AC-1: a marker before or after a reply changes nothing (' . @markers * @replies * 2 . ' pairs)');
};

subtest '123/AC-6: a Reason: line beside a marker goes with the marker' => sub {
  my $clean = sub { clean_ai_output(self => RealNormalizerBot->new, text => $_[0]) };
  is($clean->("no output\nreason: I was not addressed."), '', 'a leaked reason after no output');
  is($clean->("(no message)\nreason: I was not addressed."), '', 'after a marker without silence words');
  is($clean->("I'll stay quiet.\nReason: just housemates chatting."), '', 'a reason without any keyword');
  is($clean->("Here is the answer.\nReason: not addressed.\nI'll stay quiet."), 'Here is the answer.', 'the answer goes out without the reason');
  is($clean->("Reason: The cache is cold.\nI'll stay quiet."), '', 'a reason before the marker');
  is($clean->('Reason: The cache is cold.'), 'Reason: The cache is cold.', 'without a marker, a Reason: line is judged as before');
  is($clean->("Here is the answer.\nReason\n: the cache is cold.\n(no message)"), "Here is the answer.\nReason\n: the cache is cold.",
    'only a line that itself starts with Reason: is removed');
};

# #129: a marker line is stripped with the bot's own nick or a tool-result
# label in front, indented or repeated, or ending in CRLF; the echoed
# stay_silent result is a marker line too.
{
  package NickedRealBot;
  our @ISA = ('RealNormalizerBot');
  sub get_nickname { 'burt_bot' }
}

my $answer = 'Here is the answer.';
my $nicked = sub { clean_ai_output(self => NickedRealBot->new, text => $decoded->($_[0])) };

subtest '129/AC-1: marker lines with a nick, a label, an indent or a CRLF are stripped' => sub {
  my @markers = (
    'burt_bot: no output', "Burt, I'll stay quiet.", 'status: no output', 'success: I stayed silent.',
    'result: (no message)', "(still respecting it)\n  (still respecting it)", "no output.\r", 'success: Bot chose silence.',
    '<success>Bot chose silence.</success>', 'burt_bot: status: no output', '<burt_bot> no output',
    '  <success>Bot chose silence.</success>', 'burt_bot: <success>Bot chose silence.</success>',
    'Bot chose silence', 'Bot chose silence.</success>',
    'status: *system* Burt is staying silent', 'burt_bot: *system* still just observing',
    "status: no output.\x{A0}",
  );
  for my $marker (@markers) {
    (my $shown = $marker) =~ s/\r/\\r/g;
    $shown =~ s/\n/ \/ /g;
    $shown =~ s/\x{A0}/<NBSP>/g;
    is($nicked->("$marker\n$answer"), $answer, "the answer is kept: $shown");
    is($nicked->($marker), '', "alone, nothing: $shown");
  }
  is($nicked->("$answer\nstatus: no output\x{A0}"), $answer, 'a marker after the answer, ending in U+00A0');
  # Like an unprefixed no-output marker on main, it takes a following line of
  # punctuation only along.
  is($nicked->("$answer\nstatus: no output\n...\nSecond line."), "$answer\nSecond line.", 'a punctuation-only line after the marker goes with it');
};

subtest '129/AC-2: other lines give what they gave before' => sub {
  my @pinned = (
    ["mateu: no output\n$answer" => ''],
    ["error: no output\n$answer" => ''],
    ["I'll stay quiet. $answer" => ''],
    ["(I respected her choice.) $answer" => $answer],
    ["Bot chose silence. $answer" => ''],
    # Text after the echoed result on the same line keeps the line (D-4).
    ['Bot chose silence. Here is the answer, because the cache was cold.' => 'Bot chose silence. Here is the answer, because the cache was cold.'],
    ["Status: the build is green.\n$answer" => "Status: the build is green.\n$answer"],
    # The echoed result's tail needs the line end; U+00A0 isn't taken.
    ["success: Bot chose silence.\x{A0}\n$answer" => ''],
    ["(No response -\nsilent)\n$answer" => $answer],
    ["[No response needed -\nI chose silence]\n$answer" => $answer],
    ["$answer\n\nno output\nSecond line." => "$answer\nSecond line."],
    ["burtle: no output\n$answer" => ''],
    ["status: success: no output\n$answer" => ''],
    # Whitespace inside a marker still spans lines, as on main.
    ["(no output\n)\n$answer" => $answer],
    # A bare *system* line still continues onto the next line, as on main; with
    # a label or nick in front it stays on its own line.
    ["*system*\nThe camera is still just observing the parking lot.\n$answer" => $answer],
    ["status: *system*\nThe camera is still just observing the parking lot.\n$answer" => "status: *system*\nThe camera is still just observing the parking lot.\n$answer"],
    ["burt_bot: *system*\nThe camera is still just observing the parking lot.\n$answer" => "*system*\nThe camera is still just observing the parking lot.\n$answer"],
    # The same for the staying-silent variant (here the silence check then drops
    # the prefixed reply whole, as on main).
    ["*system*\nThe camera says it is staying silent for now.\n$answer" => $answer],
    ["status: *system*\nThe camera says it is staying silent for now.\n$answer" => ''],
    ["successful run. Bot chose silence.\n$answer" => "successful run. Bot chose silence.\n$answer"],
    # A bare "success" counts only with the closing tag (D-4).
    ['successBot chose silence.' . "\nHere is the answer, because the cache was cold." => "successBot chose silence.\nHere is the answer, because the cache was cold."],
    ["$answer\nno output\n...\nSecond line." => "$answer\nSecond line."],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    (my $shown = $input) =~ s/\n/ \/ /g;
    $shown =~ s/\x{A0}/<NBSP>/g;
    is($nicked->($input), $expected, "unchanged: $shown");
  }
};

# #132: a Reason: line beside a marker goes with the marker even when it starts
# with the bot's own nick or a status:/success:/result: label, as a marker line
# may (#129). Inputs and outputs below were measured on main and the change.
my $show = sub {
  my ($s) = @_;
  $s =~ s/\r/\\r/g;
  $s =~ s/\n/ \/ /g;
  $s =~ s/([^\x20-\x7E])/sprintf('<U+%04X>', ord $1)/ge;
  return $s;
};
my $reason = 'Reason: not addressed.';

subtest '132/AC-1: a leaked reason with the own nick or a label goes with the marker' => sub {
  my @changed = (
    ["no output\nburt_bot: $reason" => ''],
    ["no output\nburt_bot: $reason\n$answer" => $answer],
    ["$answer\nBurt, reason: not addressed.\nno output" => $answer],
    ["I'll stay quiet.\nBURT_BOT: REASON: not addressed.\n$answer" => $answer],
    ["no output\n<burt_bot> $reason\n$answer" => $answer],
    ["burt_bot: no output\nburt_bot: $reason\n$answer" => $answer],
    ["no output\n$answer\nburt_bot: $reason" => $answer],
    ["no output\nstatus: $reason\n$answer" => $answer],
    ["no output\nsuccess: $reason\n$answer" => $answer],
    ["no output\nburt_bot: result: $reason\n$answer" => $answer],
    ["no output\nburt_bot: $reason\r\n$answer" => $answer],
    ["no output\nburt_bot: $reason\x{A0}\n$answer" => $answer],
    ["<think>x</think>no output\nburt_bot: $reason\n$answer" => $answer],
    ["no output\nburt_bot: Reason: not addressed\x{E2}\x{80}\x{A6}\n$answer" => $answer],
    ["burt_bot: Reason: just housemates chatting.\nI'll stay quiet.\n$answer" => $answer],
    ["no output\nburt_bot: $reason\nHere is the answer &amp; more." => 'Here is the answer & more.'],
    ["no output\nburt_bot: $reason\n(The cache is cold.)" => '(The cache is cold.)'],
    ["no output\nburt_bot: $reason\nJust listening." => ''],
    # A genuine answer line starting with Reason: beside a marker goes too, as
    # without the nick since #123.
    ["no output\nburt_bot: Reason: the lock is taken before the fork, so the child inherits it." => ''],
    # Whitespace stays on the reason's line: the blank line before it is kept.
    ["$answer\n\nburt_bot: $reason\nSecond line.\nno output" => "$answer\n\nSecond line."],
    # A reason left on a same-line marker's line goes, as without the lead.
    ['status: (still respecting it) result: Reason: the cache was cold.' => ''],
    ['(still respecting it) burt_bot: Reason: the cache was cold.' => ''],
    # The markup step joins a <nick> tag alone on its line with the next line.
    ["no output\n<burt_bot>\n$reason\n$answer" => $answer],
    # A reasoning block at the end of the reason line joins the next line onto
    # it, so both go, as without the lead (an accepted trade-off in #132).
    # Moved to 136/AC-1: #136 keeps the line break after a reasoning block.
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'reason removed: ' . $show->($input));
  }
};

subtest '132/AC-2: other lines give what they gave before' => sub {
  my @pinned = (
    # The edited pattern on line-crossing shapes keeps main's behaviour.
    ["no output\nburt_bot: Reason\n: not addressed.\n$answer" => "Reason\n: not addressed.\n$answer"],
    ["no output\nburt_bot:\n$reason\n$answer" => "burt_bot:\n$answer"],
    ["no output\nstatus:\n$reason\n$answer" => "status:\n$answer"],
    ["no output\nburt_bot:\x{A0}$reason\n$answer" => "burt_bot: $reason\n$answer"],
    # No marker (D-2), another nick, error: (D-3), a tool-name line.
    ['burt_bot: Reason: the lock is taken before the fork, so the child inherits it.' => 'Reason: the lock is taken before the fork, so the child inherits it.'],
    ["burt_bot: $answer\nburt_bot: Reason: the cache was cold." => "$answer\nReason: the cache was cold."],
    # Moved to 138/AC-1: #138 drops a leaked reason behind the own nick.
    # Moved to 138/AC-1: #138 drops a leaked reason behind the own nick.
    ["mateu: $reason\nno output\n$answer" => "mateu: $reason\n$answer"],
    ["no output\nerror: $reason\n$answer" => "error: $reason\n$answer"],
    ["Reason: just housemates chatting.\nI'll stay quiet.\n$answer" => ''],
    # The two stay_silent cases moved to 137/AC-1: #137 counts that line as a marker.
    # The unprefixed forms.
    ['status: (still respecting it) Reason: the cache was cold.' => ''],
    # Moved to 136/AC-1: #136 keeps the line break after a reasoning block.
    ["no output\n$reason\n$answer" => $answer],
    ["no output\n$answer\n$reason" => $answer],
    ["$answer\n\n$reason\nSecond line.\nno output" => "$answer\n\nSecond line."],
    # Two #129 behaviours recorded in #132.
    ["status:\nno output\n$answer" => $answer],
    ["Burt,\nno output\n$answer" => $answer],
    ["burt_bot:\nno output\n$answer" => $answer],
    ['status: (still respecting it) was the literal note.' => 'was the literal note.'],
    ["result: (still respecting it) $answer" => $answer],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #137: a printed stay_silent tool line counts as a silence marker for the
# Reason: removal, and a tool-name line may start with the bot's own nick.
# Inputs and outputs below were measured on main and the change.
subtest '137/AC-1: a reason beside a printed stay_silent line goes, and so does an own-nick tool line' => sub {
  my @changed = (
    ["stay_silent\n$reason\n$answer" => $answer],
    ["stay_silent\nburt_bot: $reason\n$answer" => $answer],
    ["stay_silent\nstatus: $reason\n$answer" => $answer],
    ["stay_silent\n$reason" => ''],
    ["stay_silent\n$reason\n(The cache is cold.)" => '(The cache is cold.)'],
    ["burt_bot: stay_silent\n$answer" => $answer],
    ["burt_bot: save_note x\n$answer" => $answer],
    # Other spellings of the tool line, and shapes around it.
    [qq{stay_silent(reason="not addressed")\n$reason\n$answer} => $answer],
    [qq{stay_silent: {"reason": "not addressed"}\nReason: The cache is cold.\n$answer} => $answer],
    ["*stay_silent*\n$reason\n$answer" => $answer],
    ["  stay_silent\n$reason\n$answer" => $answer],
    ["stay_silent\n\n$reason\n$answer" => $answer],
    ["stay_silent\r\n$reason\r\n$answer" => $answer],
    ["stay_silent\x{A0}\n$reason\n$answer" => $answer],
    ["stay_silent\nReason: not addressed\x{E2}\x{80}\x{A6}\n$answer" => $answer],
    ["Reason: The cache is cold.\nstay_silent\n$answer" => $answer],
    ["$answer\nstay_silent\n$reason" => $answer],
    ["stay_silent\n<burt_bot>\n$reason\n$answer" => $answer],
    ["stay_silent\nburt_bot:\n$reason\n$answer" => "burt_bot:\n$answer"],
    ["<think>x</think>stay_silent\n$reason\n$answer" => $answer],
    ["stay_silent\nReason: just housemates chatting.\n$answer" => $answer],
    # A genuine Reason: line goes too, as beside a marker (accepted trade-off).
    ['stay_silent' . "\nReason: the lock is taken before the fork, so the child inherits it." => ''],
    ["stay_silent\n$answer\nReason: the lock is taken before the fork." => $answer],
    # The own nick, its alias and a <nick> tag before a tool name.
    ["Burt, stay_silent\n$reason\n$answer" => $answer],
    ["BURT_BOT: stay_silent\n$answer" => $answer],
    ["<burt_bot> stay_silent\n$reason\n$answer" => $answer],
    ["*burt_bot: stay_silent*\n$reason\n$answer" => $answer],
    ["burt_bot: *stay_silent*\n$reason\n$answer" => $answer],
    ["burt_bot: *save_note x*\n$answer" => $answer],
    ["burt_bot: * stay_silent *\n$reason\n$answer" => $answer],
    # The nick's * may follow an indent; without a nick, main's * must come first.
    ["  burt_bot: *save_note x\n$answer" => $answer],
    ["burt_bot: stay_silent\r\n$reason\r\n$answer" => $answer],
    ["burt_bot: stay_silent quietly is what I do\n$answer" => $answer],
    ["burt_bot: whois mateu\n$answer" => $answer],
    # Neighbouring steps (accepted trade-offs): the markup step joins a tag line
    # with the next line; until #136 a reasoning block joins the next line.
    ["<burt_bot>\nstay_silent\n$reason\n$answer" => $answer],
    ["<burt_bot>\nsave_note x\n$answer" => $answer],
    # Moved to 136/AC-1: #136 keeps the line break after a reasoning block.
    # Moved to 136/AC-1: #136 keeps the line break after a reasoning block.
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'stripped: ' . $show->($input));
  }
};

subtest '137/AC-2: other tool lines and shapes give what they gave before' => sub {
  my @pinned = (
    ["stay_silent\n$answer" => $answer],
    ["stay_silent\nI'll stay quiet." => ''],
    ['stay_silent reason: not addressed' => ''],
    ["stay_silent\nno output\n$answer" => $answer],
    ["<stay_silent>\n$reason\n$answer" => $answer],
    ["stay_silent <think>x</think>\n$reason\n$answer" => $answer],
    # Other tool names don't count as markers; a label or another nick isn't a lead.
    ["save_note x\n$reason\n$answer" => "$reason\n$answer"],
    ["recall_notes\nReason: The cache is cold.\n$answer" => "Reason: The cache is cold.\n$answer"],
    ["status: stay_silent\n$reason\n$answer" => "status: stay_silent\n$reason\n$answer"],
    ["mateu: stay_silent\nReason: The cache is cold.\n$answer" => "mateu: stay_silent\nReason: The cache is cold.\n$answer"],
    ["stay_silentness\nReason: The cache is cold.\n$answer" => "stay_silentness\nReason: The cache is cold.\n$answer"],
    # U+00A0 after the nick keeps main's behaviour, as for a marker line (#129).
    ["burt_bot:\x{A0}stay_silent\n$reason\n$answer" => "burt_bot: stay_silent\n$reason\n$answer"],
    # A tool line that also holds a marker phrase is stripped as a tool line, which
    # isn't a marker, so the reason stays, as on main without the nick.
    ["burt_bot: save_note this doesn't require a response from me.\n$reason\n$answer" => "$reason\n$answer"],
    ["save_note this doesn't require a response from me.\n$reason\n$answer" => "$reason\n$answer"],
    # A reason indented with U+00A0 isn't removed, as beside a marker.
    ["stay_silent\n\x{A0}$reason\n$answer" => "$reason\n$answer"],
    ["  *save_note x\n$answer" => "*save_note x\n$answer"],
    # The removal stays line-bounded; no tool line, no removal.
    ["stay_silent\nReason\n: not addressed.\n$answer" => "Reason\n: not addressed.\n$answer"],
    ["Reason: The cache is cold.\n$answer" => "Reason: The cache is cold.\n$answer"],
    ["$answer\nReason: The cache is cold." => "$answer\nReason: The cache is cold."],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #136: removing a reasoning block keeps the line break after it, unless the
# block is alone on its line or right after an address. Inputs and outputs
# below were measured on main and the change.
subtest '136/AC-1: a removed reasoning block no longer joins the next line' => sub {
  my @changed = (
    ["no output\nburt_bot: Reason: not addressed. <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["no output\nReason: not addressed. <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["no output\nReason: not addressed. <thinking>x</thinking>\nHere is the answer." => "Here is the answer."],
    ["no output\nReason: not addressed. <reason>x</reason>\nHere is the answer." => "Here is the answer."],
    ["Here is the answer. <think>x</think>\nSecond line." => "Here is the answer.\nSecond line."],
    ["no output <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["Here is the answer. <think>x</think>\n  Indented line." => "Here is the answer.\nIndented line."],
    ["Here is the answer. <think>x</think>\x{A0}\nSecond line." => "Here is the answer.\nSecond line."],
    ["Here is the answer. <think>x\n</think>\nNext." => "Here is the answer.\nNext."],
    ["Reason: The cache is cold. <think>x</think>\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["Here is the answer. <think>x</think>\nI'll stay quiet." => "Here is the answer."],
    ["Here is the answer. <think>x</think>\n<burt_bot> hi" => "Here is the answer.\nhi"],
    ["Here is the answer. <think>x</think>\nsave_note foo" => "Here is the answer."],
    ["burt_bot: no output <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["Here is the answer. <think>x</think>\nReason: The cache is cold." => "Here is the answer.\nReason: The cache is cold."],
    ["mateu: see <think>x</think>\nthe docs." => "mateu: see\nthe docs."],
    ["burt_bot: stay_silent <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["stay_silent\nReason: not addressed. <think>x</think>\nHere is the answer." => "Here is the answer."],
    # From the pre-review audit (neighbouring steps, U+0085, CRLF, two blocks).
    ["A <think>x</think>\r\nB" => "A\nB"],
    ["A <think>x</think>\x{85}B" => "A \x{85}B"],
    ["A <think>x</think>\n<think>y</think>\nB" => "A\nB"],
    ["A <think>x</think>\n<burt_bot>\nReason: not addressed.\nno output" => "A"],
    ["A <think>x</think>\nThought: hmm\nB" => "A\nB"],
    ["A <think>x</think>\nSystem (untrusted): No response needed.\nB" => "A\nB"],
    ["A <think>x</think>\n(still respecting it)\nB" => "A\nB"],
    ["A <think>x</think>\nburt_bot: no output\nB" => "A\nB"],
    ["A <think>x</think>\nstay_silent\nReason: not addressed." => "A"],
    # Moved to 138/AC-1: #138 drops a leaked reason behind the own nick.
    ["A <think>x</think>\nburt_bot: mateu: hi" => "A\nmateu: hi"],
    # From local review: a blank line after a block that follows text stays.
    ["A <think>x</think>\n\nB" => "A\n\nB"],
    # Malformed nesting (accepted trade-off): an unclosed opener before a block
    # alone on its line is left to the unclosed-<reason> strip.
    ["First. <reason>outer\n<reason>inner</reason>\nSecond." => "First."],
    # Malformed nesting and mixed tags glued before an address (accepted trade-off).
    ["A<reason>outer\n<reason>inner</reason>\nouter</reason>\nB" => "A\nB"],
    ["First.\n<reason a=\"b\">x</reason>mateu: <think>y</think>\nSecond." => "First.\nmateu:\nSecond."],
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'kept apart: ' . $show->($input));
  }
};

subtest '136/AC-2: blocks alone on a line, inline blocks and addresses give what they gave before' => sub {
  my @pinned = (
    ["First.\n<think>x</think>\nSecond." => "First.\nSecond."],
    ["First.\n  <think>x</think>  \nSecond." => "First.\nSecond."],
    ["<think>x</think>\n\nAnswer." => "Answer."],
    ["<think>\nline1\nline2\n</think>\n\nAnswer." => "Answer."],
    ["<think>x</think>\r\nAnswer." => "Answer."],
    ["First.\r\n<think>x</think>\r\nSecond." => "First.\nSecond."],
    ["Answer.\n<think>x</think>" => "Answer."],
    ["<THINK>x</THINK>\nAnswer." => "Answer."],
    ["<think>a</think> text\n<think>b</think>\nmore" => "text\nmore"],
    ["<think>a</think>\n<think>b</think>\nAnswer." => "Answer."],
    ["<think>a</think>\ntext\n<think>b</think>\nmore" => "text\nmore"],
    ["<think>x</think>Answer" => "Answer"],
    ["<think>x</think> Answer.\nMore." => "Answer.\nMore."],
    ["Answer.<think>x</think>" => "Answer."],
    ["A <think>x</think> B" => "A B"],
    ["<think>hidden</think>  <\@mateu>  hello  \nsave_note foo\n" => "mateu: hello"],
    ["<thinking>internal</thinking> <nick> retry" => "nick: retry"],
    ["<reason>skip</reason>\nhello there" => "hello there"],
    ["Answer.\n<reason>not addressed</reason>" => "Answer."],
    ["<reason>bot-to-bot banter</reason> I'll stay quiet." => ""],
    ["<reason>Never closed, bot-to-bot banter" => ""],
    ["<think>x</think>\x{A0}\nAnswer" => "Answer"],
    ["First.\n<think>x</think>\x{A0}\nSecond." => "First.\nSecond."],
    ["Reason: not addressed. <think>x</think>\nHere is the answer." => ""],
    ["Thought: hmm\nAnswer." => "Answer."],
    ["mateu: <think>x</think>\nHere is the answer." => "mateu: Here is the answer."],
    ["burt_bot: <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["burt_bot: mateu: <think>x</think>\nHere is the answer." => "mateu: Here is the answer."],
    ["mateu, <think>x</think>\n\nHere is the answer." => "mateu, Here is the answer."],
    ["Reason: <think>x</think>\nnot addressed.\nHere is the answer." => ""],
    ["mateu: <reason>not addressed</reason>\nHere is the answer." => "mateu: Here is the answer."],
    ["<mateu> <think>x</think>\nHere is the answer." => "mateu: Here is the answer."],
    ["no output\n<think>x</think>\nHere is the answer." => "Here is the answer."],
    ["<think>x</think>\nReason: not addressed.\nHere is the answer." => ""],
    ["<think>x</think>\nno output\nHere is the answer." => "Here is the answer."],
    ["no output <think>x</think>" => ""],
    ["(still respecting it) <think>x</think>\nHere is the answer." => "Here is the answer."],
    ["stay_silent <think>x</think>\nReason: not addressed.\nHere is the answer." => "Here is the answer."],
    # Two blocks on a line or after an address; unmatched, nested and encoded tags.
    ["First.\n<think>x</thinking>\nSecond." => "First.\nthink: x</thinking>\nSecond."],
    ["First.\n<think><think>a</think></think>\nSecond." => "First.\n</think>\nSecond."],
    ["First.\n<reason>x</reason> <think>y</think>\nSecond." => "First.\nSecond."],
    ["mateu: <think>x</think> <think>y</think>\nA" => "mateu: A"],
    ["&lt;think&gt;x&lt;/think&gt;\nA" => "<think>x</think>\nA"],
    # From local review: Thought: lines, glued and attributed blocks, CR, blank and indented lines, mixed tags.
    ["Thought: hidden\n<reason>internal</reason>\n  Here is the answer." => "Here is the answer."],
    ["Thought: hidden\n<think>internal</think>\n  Here is the answer." => "Here is the answer."],
    ["Thought: hidden\n<reason>internal</reason> Here is the answer." => "Here is the answer."],
    ["<think>x</think>Note: <think>y</think>\nHere is the answer." => "Note: Here is the answer."],
    ["<think mode=\"brief\">x</think>Note: <think>y</think>\nHere is the answer." => "Note: Here is the answer."],
    ["First.\n\r<think>x</think>\nSecond." => "First.\nSecond."],
    ["First.\n<think>y</think> <reason>x</reason>\nSecond." => "First.\nSecond."],
    ["<think>x</think> Answer.\nMore." => "Answer.\nMore."],
    ["<think>x</think>mateu: <think>y</think>\nA" => "mateu: A"],
    ["mateu: <reason>a</reason> <think>b</think>\nA" => "mateu: A"],
    ["First.\n<think>x</think>\n\nSecond." => "First.\nSecond."],
    ["First.\n\n<think>x</think>\n\nSecond." => "First.\n\nSecond."],
    ["First.\n<think>x</think>\n  Indented." => "First.\nIndented."],
    ["First.\n<think>a</think> <think>b</think>\n\nSecond." => "First.\nSecond."],
    ["\@mateu: <think>x</think>\nA" => "\@mateu: A"],
    # Any whitespace but a line feed before a line-start block; <reason> after the
    # Thought: strip; U+00A0 after an inline block.
    ["A\n\x{85}<think>x</think>\nB" => "A\n\x{85}B"],
    ["A\n\x{B}<think>x</think>\nB" => "A\n\x{B}B"],
    ["A\n\n<think>x</think>\nB" => "A\n\nB"],
    ["Thought: hidden <reason>x\nB\n</reason>\nHere is the answer." => ""],
    ["A<think>x</think>\x{A0}B" => "AB"],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #138: a reply that starts with a leaked reason behind the bot's own nick, a
# <nick> tag or a tool-result label, with no marker or stay_silent line beside
# it, is dropped as the same reply without the lead is. Measured on main and
# the change.
my @reason_bodies = (
  "Reason: not addressed.",
  "Reason: not addressed.\nHere is the answer.",
  "Reason\n: not addressed.\nHere is the answer.",
  "Reason: not addressed.\r\nHere is the answer.",
  "Reason: not addressed.\x{A0}\nHere is the answer.",
  "Reason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer.",
  "Reason: not addressed. <think>x</think>\nHere is the answer.",
  "Reason: not addressed.\n(The cache is cold.)",
);

subtest '138/AC-1: a leaked reason behind an own-nick or label lead is dropped, as without the lead' => sub {
  for my $body (@reason_bodies) {
    is($nicked->($body), '', 'dropped without a lead: ' . $show->($body));
    for my $lead ("burt_bot: ", "Burt, ", "BURT_BOT: ", "<burt_bot> ", "<\@burt_bot>: ", "status: ", "burt_bot: result: ") {
      is($nicked->("$lead$body"), '', 'dropped with the lead too: ' . $show->("$lead$body"));
    }
  }
  my @changed = (
    # Moved here from #132's and #136's pins.
    ["burt_bot: $reason" => ''],
    ["burt_bot: $reason\n$answer" => ''],
    ["burt_bot: Reason: not addressed. <think>x</think>\nHere is the answer." => ''],
    # Indents, blank lines, reasoning before the lead, tags, the length limit without the lead.
    ["\n\nburt_bot: Reason: not addressed." => ""],
    ["<think>x</think>burt_bot: Reason: not addressed." => ""],
    ["<success>Reason: not addressed.</success>" => ""],
    ["  burt_bot: Reason: not addressed." => ""],
    ["burt: Reason: not addressed." => ""],
    ["burt_bot: <think>x</think>\nReason: not addressed.\nHere is the answer." => ""],
    ["Thought: x\nburt_bot: Reason: not addressed.\nHere is the answer." => ""],
    ["burt_bot: Reason: The cache is cold.\nnot addressed to me." => ""],
    ["burt_bot: REASON:not addressed." => ""],
    ["burt_bot: Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["burt_bot: Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["burt_bot: Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["<\@burt_bot>: Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["burt_bot: Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}" => ""],
    ["  <burt_bot> Reason: not addressed." => ""],
    ["burt_bot: <success>Reason: not addressed.</success>" => ""],
    ["<success>Reason: not addressed.</success>" => ""],
    ["burt_bot: Reason: The cache is cold.\nsave_note not addressed.\nHere is the answer." => ""],
    ["<burt_bot>\nReason: not addressed.\nHere is the answer." => ""],
    ["<success>\nReason: not addressed." => ""],
    ["burt_bot: <success>\nReason: not addressed." => ""],
    # A stay_silent line after a reason the Reason: removal can't see.
    ["burt_bot: <success>Reason: not addressed.</success>\nstay_silent\nHere is the answer." => ""],
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'dropped: ' . $show->($input));
  }
};

subtest '138/AC-2: no lead, other leads, markers, no keyword and long replies give what they gave before' => sub {
  my @pinned = (
    ["Reason: not addressed." => ""],
    ["Reason: not addressed.\nHere is the answer." => ""],
    ["Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => ""],
    ["Reason: not addressed.\nno output\nHere is the answer." => ""],
    ["Reason: The cache is cold." => "Reason: The cache is cold."],
    ["Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["Reason\n: not addressed.\nHere is the answer." => ""],
    ["Reason: not addressed.\r\nHere is the answer." => ""],
    ["Reason: not addressed.\x{A0}\nHere is the answer." => ""],
    ["Reason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer." => ""],
    ["Reason: not addressed. <think>x</think>\nHere is the answer." => ""],
    ["Reason: not addressed.\n(The cache is cold.)" => ""],
    ["Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["mateu: Reason: not addressed." => "mateu: Reason: not addressed."],
    ["error: Reason: not addressed." => "error: Reason: not addressed."],
    ["burt_bot:\nReason: not addressed." => "burt_bot:\nReason: not addressed."],
    ["burt_bot:\x{A0}Reason: not addressed." => "burt_bot: Reason: not addressed."],
    ["mateu: Reason: not addressed.\nHere is the answer." => "mateu: Reason: not addressed.\nHere is the answer."],
    ["error: Reason: not addressed.\nHere is the answer." => "error: Reason: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: not addressed.\nHere is the answer." => "burt_bot:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed.\nHere is the answer." => "burt_bot: Reason: not addressed.\nHere is the answer."],
    ["mateu: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "mateu: Reason: just housemates chatting.\nHere is the answer."],
    ["error: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "error: Reason: just housemates chatting.\nHere is the answer."],
    ["burt_bot:\nReason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "burt_bot:\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "burt_bot: Reason: just housemates chatting.\nHere is the answer."],
    ["mateu: Reason: not addressed.\nno output\nHere is the answer." => "mateu: Reason: not addressed.\nHere is the answer."],
    ["error: Reason: not addressed.\nno output\nHere is the answer." => "error: Reason: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: not addressed.\nno output\nHere is the answer." => "burt_bot:\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed.\nno output\nHere is the answer." => "burt_bot: Reason: not addressed.\nHere is the answer."],
    ["mateu: Reason: The cache is cold." => "mateu: Reason: The cache is cold."],
    ["error: Reason: The cache is cold." => "error: Reason: The cache is cold."],
    ["burt_bot:\nReason: The cache is cold." => "burt_bot:\nReason: The cache is cold."],
    ["burt_bot:\x{A0}Reason: The cache is cold." => "burt_bot: Reason: The cache is cold."],
    ["mateu: Reason: The cache is cold.\nHere is the answer." => "mateu: Reason: The cache is cold.\nHere is the answer."],
    ["error: Reason: The cache is cold.\nHere is the answer." => "error: Reason: The cache is cold.\nHere is the answer."],
    ["burt_bot:\nReason: The cache is cold.\nHere is the answer." => "burt_bot:\nReason: The cache is cold.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: The cache is cold.\nHere is the answer." => "burt_bot: Reason: The cache is cold.\nHere is the answer."],
    ["mateu: Reason: the lock is taken before the fork, so the child inherits it." => "mateu: Reason: the lock is taken before the fork, so the child inherits it."],
    ["error: Reason: the lock is taken before the fork, so the child inherits it." => "error: Reason: the lock is taken before the fork, so the child inherits it."],
    ["burt_bot:\nReason: the lock is taken before the fork, so the child inherits it." => "burt_bot:\nReason: the lock is taken before the fork, so the child inherits it."],
    ["burt_bot:\x{A0}Reason: the lock is taken before the fork, so the child inherits it." => "burt_bot: Reason: the lock is taken before the fork, so the child inherits it."],
    ["mateu: Reason\n: not addressed.\nHere is the answer." => "mateu: Reason\n: not addressed.\nHere is the answer."],
    ["error: Reason\n: not addressed.\nHere is the answer." => "error: Reason\n: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason\n: not addressed.\nHere is the answer." => "burt_bot:\nReason\n: not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason\n: not addressed.\nHere is the answer." => "burt_bot: Reason\n: not addressed.\nHere is the answer."],
    ["mateu: Reason: not addressed.\r\nHere is the answer." => "mateu: Reason: not addressed.\nHere is the answer."],
    ["error: Reason: not addressed.\r\nHere is the answer." => "error: Reason: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: not addressed.\r\nHere is the answer." => "burt_bot:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed.\r\nHere is the answer." => "burt_bot: Reason: not addressed.\nHere is the answer."],
    ["mateu: Reason: not addressed.\x{A0}\nHere is the answer." => "mateu: Reason: not addressed.\nHere is the answer."],
    ["error: Reason: not addressed.\x{A0}\nHere is the answer." => "error: Reason: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: not addressed.\x{A0}\nHere is the answer." => "burt_bot:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed.\x{A0}\nHere is the answer." => "burt_bot: Reason: not addressed.\nHere is the answer."],
    ["mateu: Reason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer." => "mateu: Reason: not addressed...\nHere is the answer."],
    ["error: Reason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer." => "error: Reason: not addressed...\nHere is the answer."],
    ["burt_bot:\nReason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer." => "burt_bot:\nReason: not addressed...\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed\x{E2}\x{80}\x{A6}\nHere is the answer." => "burt_bot: Reason: not addressed...\nHere is the answer."],
    ["mateu: Reason: not addressed. <think>x</think>\nHere is the answer." => "mateu: Reason: not addressed.\nHere is the answer."],
    ["error: Reason: not addressed. <think>x</think>\nHere is the answer." => "error: Reason: not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: not addressed. <think>x</think>\nHere is the answer." => "burt_bot:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: not addressed. <think>x</think>\nHere is the answer." => "burt_bot: Reason: not addressed.\nHere is the answer."],
    ["mateu: Reason: not addressed.\n(The cache is cold.)" => "mateu: Reason: not addressed.\n(The cache is cold.)"],
    ["error: Reason: not addressed.\n(The cache is cold.)" => "error: Reason: not addressed.\n(The cache is cold.)"],
    ["burt_bot:\nReason: not addressed.\n(The cache is cold.)" => "burt_bot:\nReason: not addressed.\n(The cache is cold.)"],
    ["burt_bot:\x{A0}Reason: not addressed.\n(The cache is cold.)" => "burt_bot: Reason: not addressed.\n(The cache is cold.)"],
    ["mateu: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "mateu: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["error: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "error: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["burt_bot:\nReason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "burt_bot:\nReason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["burt_bot:\x{A0}Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "burt_bot: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["burt_bot: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["Burt, Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["BURT_BOT: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["<burt_bot> Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["<\@burt_bot>: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["status: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["burt_bot: result: Reason: just housemates chatting.\nI'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["burt_bot: Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["Burt, Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["BURT_BOT: Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["<burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["<\@burt_bot>: Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["status: Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["burt_bot: result: Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["burt_bot: Reason: The cache is cold." => "Reason: The cache is cold."],
    ["Burt, Reason: The cache is cold." => "Reason: The cache is cold."],
    ["BURT_BOT: Reason: The cache is cold." => "Reason: The cache is cold."],
    ["<burt_bot> Reason: The cache is cold." => "Reason: The cache is cold."],
    ["<\@burt_bot>: Reason: The cache is cold." => "Reason: The cache is cold."],
    ["status: Reason: The cache is cold." => "status: Reason: The cache is cold."],
    ["burt_bot: result: Reason: The cache is cold." => "result: Reason: The cache is cold."],
    ["burt_bot: Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["Burt, Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["BURT_BOT: Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["<burt_bot> Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["<\@burt_bot>: Reason: The cache is cold.\nHere is the answer." => "Reason: The cache is cold.\nHere is the answer."],
    ["status: Reason: The cache is cold.\nHere is the answer." => "status: Reason: The cache is cold.\nHere is the answer."],
    ["burt_bot: result: Reason: The cache is cold.\nHere is the answer." => "result: Reason: The cache is cold.\nHere is the answer."],
    ["burt_bot: Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["Burt, Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["BURT_BOT: Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["<burt_bot> Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["<\@burt_bot>: Reason: the lock is taken before the fork, so the child inherits it." => "Reason: the lock is taken before the fork, so the child inherits it."],
    ["status: Reason: the lock is taken before the fork, so the child inherits it." => "status: Reason: the lock is taken before the fork, so the child inherits it."],
    ["burt_bot: result: Reason: the lock is taken before the fork, so the child inherits it." => "result: Reason: the lock is taken before the fork, so the child inherits it."],
    ["burt_bot: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["Burt, Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["BURT_BOT: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["<burt_bot> Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["<\@burt_bot>: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["status: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "status: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["burt_bot: result: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer." => "result: Reason: The cache is cold and the queue is very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very very long, not addressed.\nHere is the answer."],
    ["save_note x\nburt_bot: Reason: not addressed." => "Reason: not addressed."],
    ["save_note x\nReason: not addressed." => "Reason: not addressed."],
    ["<success>burt_bot: Reason: not addressed.</success>" => "success: burt_bot: Reason: not addressed.</success>"],
    ["burt_bot: Reason: not addressed.</reason>" => ""],
    ["Here is the answer.\nburt_bot: Reason: not addressed." => "Here is the answer.\nReason: not addressed."],
    ["burt_bot: mateu: hi there" => "mateu: hi there"],
    ["burt_bot: Here is the answer." => "Here is the answer."],
    ["status:\nReason: not addressed.\nHere is the answer." => "status:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot: result:\nReason: not addressed.\nHere is the answer." => "result:\nReason: not addressed.\nHere is the answer."],
    ["burt_bot\n: Reason: not addressed.\nHere is the answer." => "burt_bot\n: Reason: not addressed.\nHere is the answer."],
    ["burt_bot: Here.\nburt_bot: Reason: not addressed." => "Here.\nReason: not addressed."],
    ["burt_bot&#58; Reason: not addressed." => "burt_bot: Reason: not addressed."],
    ["<think>x</think>\nReason: not addressed.\nHere is the answer." => ""],
    ["Thought: x\nReason: not addressed.\nHere is the answer." => ""],
    ["System (untrusted): No response needed.\nburt_bot: Reason: not addressed.\nHere is the answer." => "Reason: not addressed.\nHere is the answer."],
    ["System (untrusted): No response needed.\nReason: not addressed.\nHere is the answer." => "Reason: not addressed.\nHere is the answer."],
    ["end_turn:\nReason: not addressed.\nHere is the answer." => "Reason: not addressed.\nHere is the answer."],
    ["status: (still respecting it) burt_bot: Reason: not addressed.\nHere is the answer." => "Here is the answer."],
    ["burt_bot: Reason: not addressed.\nstay_silent\nHere is the answer." => "Here is the answer."],
    ["burt_bot: Reasons: not addressed." => "Reasons: not addressed."],
    ["burt_bot: Reasoning: not addressed.\nHere is the answer." => "Reasoning: not addressed.\nHere is the answer."],
    ["burt_bot: The reason: not addressed." => "The reason: not addressed."],
    ["burt_bot: Reason - not addressed." => "Reason - not addressed."],
    ["Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => ""],
    ["Reason: not addressed, xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}\x{E2}\x{80}\x{A6}" => ""],
    ["Reason: not addressed.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\x{E2}\x{80}\x{A6}" => "Reason: not addressed.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx..."],
    ["Reason: not addressed.\nHere is the answer.\nsave_note xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" => "Reason: not addressed.\nHere is the answer."],
    ["status: Reason: we don't banter unprompted.\nHere is the answer." => "Here is the answer."],
    ["Reason: we don't banter unprompted.\nHere is the answer." => ""],
    ["Reason: The cache is cold.\nsave_note not addressed.\nHere is the answer." => ""],
    # A stay_silent line beside a lead-reason the removal takes: the answer goes out.
    ["Reason: not addressed.</success>\nstay_silent\nHere is the answer." => ""],
    ["burt_bot: Reason: not addressed.\nstay_silent\nHere is the answer." => "Here is the answer."],
    ["stay_silent\nburt_bot: Reason: not addressed.\nHere is the answer." => "Here is the answer."],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #144: an indented <nick> tag at a line start is handled like an unindented
# one. Inputs and outputs below were measured on main and the change; each
# changed value equals what main gives the same reply without the indent.
subtest '144/AC-1: an indented <nick> tag at a line start is handled like an unindented one' => sub {
  my @changed = (
    ["  <burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["  <mateu> hello" => "mateu: hello"],
    ["\t<mateu> hello" => "mateu: hello"],
    ["  <burt_bot> hello there" => "hello there"],
    ["  <mateu>\nhello" => "mateu: hello"],
    ["First line.\n  <mateu> second" => "First line.\nmateu: second"],
    ["  <F> is a filehandle" => "F: is a filehandle"],
    ["\x{A0}<mateu> hello" => "mateu: hello"],
    ["\t<burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot> hello" => "hello"],
    ["\x{3000}<mateu> hello" => "mateu: hello"],
    ["  <mateu>\r\nhello" => "mateu: hello"],
    ["  <mateu>\n\nhello" => "mateu: hello"],
    ["  <mateu>:\nhello" => "mateu: hello"],
    ["  <mateu>   \nhello" => "mateu: hello"],
    ["  < mateu > hello" => "mateu: hello"],
    ["  <\@ mateu> hello" => "mateu: hello"],
    ["  <mateu>" => "mateu:"],
    ["First.\n  <mateu>" => "First.\nmateu:"],
    ["Here is the answer.\n  <mateu> hi" => "Here is the answer.\nmateu: hi"],
    ["Here is the answer. <think>x</think>\n  <mateu> hi" => "Here is the answer.\nmateu: hi"],
    ["  <think>x</think> <mateu> hello" => "mateu: hello"],
    ["  <burt_bot>\nstay_silent\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot>\nno output\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot> no output\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot> status: no output\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot> mateu: hi" => "mateu: hi"],
    ["  <treb_bot> hello" => "treb_bot: hello"],
    ["  <mateu> <think>x</think>\nhello" => "mateu: hello"],
    ["  <burt_bot> I'll stay quiet.\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot> (still respecting it)\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["\x{3000}<burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot> stay_silent\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot> no output\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot> Reason: not addressed.\nstay_silent\nHere is the answer." => "Here is the answer."],
    ["\x{A0}<burt_bot>\nReason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["  <burt_bot> (still respecting it)\n  <burt_bot> (still respecting it)\nHere is the answer." => "Here is the answer."],
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'as without the indent: ' . $show->($input));
  }
};

subtest '144/AC-2: unindented tags, mid-line tags and encoded tags give what they gave before' => sub {
  my @pinned = (
    ["  <burt_bot> Reason: not addressed." => ""],
    ["  <\@mateu>: hello" => "mateu: hello"],
    ["<mateu> hello" => "mateu: hello"],
    # The mid-line `  x <y> z` moved to 145/AC-1: #145 keeps those brackets.
    ["<think>x</think>  <mateu> hello" => "mateu: hello"],
    ["  <burt_bot>\nReason: not addressed.\nHere is the answer." => ""],
    ["  <burt_bot> Reason: not addressed.\nHere is the answer." => ""],
    ["  <burt_bot> <success>Reason: not addressed.</success>" => ""],
    ["  &lt;mateu&gt; hello" => "<mateu> hello"],
    ["  *<burt_bot> stay_silent*\nHere is the answer." => "*burt_bot stay_silent*\nHere is the answer."],
    ["\x{A0}<burt_bot> Reason: not addressed." => ""],
    # From local review (accepted trade-offs): an indented line continues a Thought:
    # block; the top check counts the indent toward its limit; any <word> at a
    # line start is rewritten, indented or not (#145).
    ["Thought: hidden\n  <mateu> hello" => ""],
    ["  <burt_bot> Reason: not addressed.\n" . ('x' x 376) => "Reason: not addressed.\n" . ('x' x 376)],
    ["  <p>Hello</p>" => "p: Hello</p>"],
    ["  <end_turn> is a marker." => "is a marker."],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #145: angle brackets in code and text go out as written. Mid-line, only
# <@nick>, the own nick and unglued tool-result tags lose their brackets, and
# nothing inside a ``` fence or a `code` span is rewritten. Inputs and outputs
# below were measured on main and the change.
subtest '145/AC-1: code and other angle brackets go out as written' => sub {
  my @changed = (
    ["  x <y> z" => "x <y> z"],
    # A reply already holding the placeholder characters is rewritten without
    # setting code aside (accepted trade-off); D-1 still applies.
    ["\x{E000} `<\@mateu>` and \$d=<F>" => "\x{E000} `mateu` and \$d=<F>"],
    ["Use `\$d=<F>` to read a line." => "Use `\$d=<F>` to read a line."],
    ["In Perl, while (<STDIN>) reads lines." => "In Perl, while (<STDIN>) reads lines."],
    ["Map<String> in Java" => "Map<String> in Java"],
    ["the <b>bold</b> tag" => "the <b>bold</b> tag"],
    ["phschafft: it's the mux eating it - `\$d=<F>` came out as `\$d=F`" => "phschafft: it's the mux eating it - `\$d=<F>` came out as `\$d=F`"],
    ["`<F>` is a filehandle" => "`<F>` is a filehandle"],
    ["```perl\nwhile (<STDIN>) { print }\n```" => "```perl\nwhile (<STDIN>) { print }\n```"],
    ["```\n<STDIN>\nnext line\n```" => "```\n<STDIN>\nnext line\n```"],
    ["Here:\n```\n<F> is read\n```\nDone." => "Here:\n```\n<F> is read\n```\nDone."],
    ["```perl\n<F>\n```\n<mateu> thanks" => "```perl\n<F>\n```\nmateu: thanks"],
    ["  ```\n<F>\n  ```" => "```\n<F>\n```"],
    ["```\n<F>" => "```\n<F>"],
    ["Use ```<F>``` here." => "Use ```<F>``` here."],
    ["`<\@mateu>` is how you ping" => "`<\@mateu>` is how you ping"],
    ["```\r\n<STDIN>\r\n```" => "```\n<STDIN>\n```"],
    ["hey <mateu> look" => "hey <mateu> look"],
    ["Result<Status> and Option<Result>" => "Result<Status> and Option<Result>"],
    ["Vec<u8> and HashMap<String, u32>" => "Vec<u8> and HashMap<String, u32>"],
    ["a<b>c" => "a<b>c"],
    ["x < y > z" => "x < y > z"],
    ["```<F>``` is code\n<mateu> hi" => "```<F>``` is code\nmateu: hi"],
    ["```\ncode\n```\n```\n<F>\n```\n<mateu> hi" => "```\ncode\n```\n```\n<F>\n```\nmateu: hi"],
    ["```\n<mateu> hi\n```\n<mateu> bye" => "```\n<mateu> hi\n```\nmateu: bye"],
    ["no output\n```\n<F>\n```" => "```\n<F>\n```"],
    ["```perl\n<STDIN>\n```\nburt_bot: <success>Bot chose silence.</success>\nHere is the answer." => "```perl\n<STDIN>\n```\nHere is the answer."],
    ["it's `<F> here and <\@mateu> there" => "it's `<F> here and mateu there"],
    ["`<success>` is the tag" => "`<success>` is the tag"],
    ["`<burt_bot>` hi" => "`<burt_bot>` hi"],
    ["`<\@mateu>`\n<mateu> hi" => "`<\@mateu>`\nmateu: hi"],
    ["<mateu> `<F>` thanks" => "mateu: `<F>` thanks"],
    ["Result<Error> and Box<Response>" => "Result<Error> and Box<Response>"],
    ["<think>x</think>```\n<F>\n```" => "```\n<F>\n```"],
    ["burt_bot: <success>Reason: no human\n```\n<success>Bot chose silence.</success>\n```\nAnswer here." => ""],
    ["Use ``<\@mateu>`` here." => "Use ``<\@mateu>`` here."],
    ["A `span that reads\n<\@mateu>` across lines." => "A `span that reads\n<\@mateu>` across lines."],
    ["```perl\n```info\n<\@mateu> still code\n```\n<mateu> hello" => "```perl\n```info\n<\@mateu> still code\n```\nmateu: hello"],
    ["~~~\n<STDIN>\n~~~\n<mateu> hello" => "~~~\n<STDIN>\n~~~\nmateu: hello"],
    ["(<no> output)" => "(<no> output)"],
    ["```\ncode\n``` trailing\n<mateu> hi\n```\n<mateu> bye" => "```\ncode\n``` trailing\n<mateu> hi\n```\nmateu: bye"],
    ["``` \n<F>\n```" => "```\n<F>\n```"],
    ["````\n```\n<F>\n```\n````\n<mateu> hi" => "````\n```\n<F>\n```\n````\nmateu: hi"],
    ["A `open\n~~~\n<F>\n~~~\nclose` and <\@mateu>" => "A `open\n~~~\n<F>\n~~~\nclose` and mateu"],
    ["A `open\n```\n<F>\n```\nclose` and <\@mateu>" => "A `open\n```\n<F>\n```\nclose` and mateu"],
    ["~~~\ncode\n    ~~~\n<F>\n~~~\n<mateu> hi" => "~~~\ncode\n~~~\n<F>\n~~~\nmateu: hi"],
    ["```\ncode\n    ```\n<F>\n```\n<mateu> hi" => "```\ncode\n```\n<F>\n```\nmateu: hi"],
    ["A \\` then `<\@mateu>` and <\@mateu>" => "A \\` then `<\@mateu>` and mateu"],
    ["<mateu>:\n```\n<F>\n```" => "mateu: ```\n<F>\n```"],
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'as written: ' . $show->($input));
  }
};

subtest '145/AC-2: addresses, the own nick, <@nick> and tool-result tags give what they gave before' => sub {
  my @pinned = (
    ["<F> is a filehandle" => "F: is a filehandle"],
    ["<mateu>\n```\ncode\n```" => "mateu: ```\ncode\n```"],
    ["see `a` <\@mateu> and `b`" => "see `a` mateu and `b`"],
    ["hey <\@mateu> look" => "hey mateu look"],
    ["hey < \@ mateu > look" => "hey mateu look"],
    ["hey <burt_bot> look" => "hey burt_bot look"],
    ["hey <Burt> look" => "hey Burt look"],
    ["burt_bot: <success>Bot chose silence.</success>\nHere is the answer." => "Here is the answer."],
    ["  <success>Bot chose silence.</success>\nHere is the answer." => "Here is the answer."],
    ["burt_bot: <status>no output\nHere is the answer." => "statusno output\nHere is the answer."],
    ["burt_bot: <result>(no message)\nHere is the answer." => "result(no message)\nHere is the answer."],
    ["burt_bot: <output>no output</output>\nHere is the answer." => "outputno output</output>\nHere is the answer."],
    ["<success>Bot chose silence.</success>\nHere is the answer." => "Here is the answer."],
    ["burt_bot: <SUCCESS>Bot chose silence.</SUCCESS>\nHere is the answer." => "Here is the answer."],
    ["*<burt_bot> stay_silent*\nHere is the answer." => "*burt_bot stay_silent*\nHere is the answer."],
    ["x <burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "x burt_bot Reason: not addressed.\nHere is the answer."],
    ["<mateu> hello" => "mateu: hello"],
    ["  <mateu> hello" => "mateu: hello"],
    ["<\@mateu>: hello" => "mateu: hello"],
    ["<burt_bot> Reason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["<thinking>internal</thinking> <nick> retry" => "nick: retry"],
    ["<think>hidden</think>  <\@mateu>  hello  \nsave_note foo\n" => "mateu: hello"],
    ["&lt;F&gt; is encoded" => "<F> is encoded"],
    ["<mateu>   \nhello" => "mateu: hello"],
    ["<mateu>\n\nhello" => "mateu: hello"],
    ["<mateu>\r\nhello" => "mateu: hello"],
    ["<mateu>\x{A0}\nhello" => "mateu: hello"],
    ["<mateu>" => "mateu:"],
    ["<mateu>\n" => "mateu:"],
    ["First.\n<mateu>\n" => "First.\nmateu:"],
    ["<burt_bot>\nReason: not addressed.\nno output\nHere is the answer." => "Here is the answer."],
    ["<burt_bot>\nno output\nHere is the answer." => "Here is the answer."],
    ["<burt_bot>\nstay_silent\nHere is the answer." => "Here is the answer."],
    ["<burt_bot>\n\n" => "burt_bot:"],
    ["<mateu>:\n```\ncode\n```" => "mateu: ```\ncode\n```"],
    ["```\nno output\n```\nHere is the answer." => "```\n```\nHere is the answer."],
    ["a `x` <burt_bot> b" => "a `x` burt_bot b"],
    ["x <Error> y" => "x Error y"],
    ["(<status>) no output" => ""],
    ["burt_bot: <success>\nBot chose silence.</success>\nHere is the answer." => "success\nHere is the answer."],
    ["  <SUCCESS>Bot chose silence.</SUCCESS>\nHere is the answer." => "Here is the answer."],
    ["<success>no output</success>\nHere is the answer." => ""],
    ["Here is the answer. <think>x</think>\n<mateu> hi" => "Here is the answer.\nmateu: hi"],
    ["caf\x{C3}\x{A9} <\@mateu>" => "caf\x{E9} mateu"],
    ["&lt;\@mateu&gt; hi" => "<\@mateu> hi"],
    ["burt_bot: <stay_silent>\nReason: cache details\nAnswer here." => "Answer here."],
    ["burt_bot: <recall_notes> foo\nAnswer here." => "Answer here."],
    ["```\ncode\n````\n<mateu> hello" => "```\ncode\n````\nmateu: hello"],
    ["Try <\@mateu><success> and <burt_bot><status>." => "Try mateusuccess and burt_botstatus."],
    ["x `a` `b` <\@mateu>" => "x `a` `b` mateu"],
    ["    ```\n<F>\n<mateu> hi" => "```\nF: mateu: hi"],
    ["<burt_bot>:\n```\ncode\n```\nAnswer here." => "```\ncode\n```\nAnswer here."],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #148: a tool call printed as text (<|function=stay_silent|>{...}|>) never
# reaches IRC. Inputs and outputs were measured on main and the change.
my @leaked_148 = (
  q{<|function=stay_silent|>{"reason": "mateu's 'all good here, how about for you?' answers phschafft's earlier 'all good?' - it's a human-to-human exchange, not addressed to me."}|>},
  q{<|function=stay_silent|>{"reason": "phschafft's SIRTX update is a general channel share aimed at the room (mateu), not addressed to me; his earlier welcome to comment was for the roll-call exchange, which I already answered."}|>},
);

subtest '148/AC-1: a printed tool call goes, and a printed stay_silent call counts as silence' => sub {
  my @changed = (
    (map { [$_ => ''] } @leaked_148),
    [qq{<|function=stay_silent|>{"reason": "not addressed"}|>\n$answer} => $answer],
    [qq{$answer <|function=stay_silent|>{"reason": "banter"}|>} => $answer],
    [qq{<|function=stay_silent|>{\n  "reason": "human-to-human exchange"\n}|>} => ''],
    [q{<|function=stay_silent|>{"reason": "not addressed"}} => ''],
    [q{<|function=stay_silent|>} => ''],
    [qq{<|function=stay_silent|>\n$answer} => $answer],
    [q{burt_bot: <|function=stay_silent|>{"reason": "not addressed"}|>} => ''],
    [q{status: <|function=stay_silent|>{"reason": "x"}|>} => ''],
    [q{mateu: <|function=stay_silent|>{"reason": "x"}|>} => ''],
    [q{<function=stay_silent>{"reason": "not addressed"}</function>} => ''],
    [q{<|function=stay_silent|>{"reason": "x"}<|/function|>} => ''],
    [q{<| function = Stay_Silent |>{"reason": "x"}|>} => ''],
    [q{<|FUNCTION=stay_silent|>{"reason": "x"}|>} => ''],
    [qq{<|function=save_note|>{"nick": "mateu", "content": "likes SIRTX"}|>\n$answer} => $answer],
    [qq{<|function=search_web|>{"query": "SIRTX"}|>\n$answer} => $answer],
    # Beside a Reason: line, which goes with it as beside a printed stay_silent line.
    [qq{<|function=stay_silent|>{"reason": "x"}|>\n$reason} => ''],
    [qq{<|function=stay_silent|>{"reason": "x"}|>\n$reason\n$answer} => $answer],
    [qq{burt_bot: $reason\n<|function=stay_silent|>{"reason": "x"}|>\n$answer} => $answer],
    # Two calls on one line; a call without a closer must not run on to a later one.
    [qq{<|function=recall_notes|>{"nick": "mateu"}|><|function=stay_silent|>{"reason": "x"}|>\n$answer} => $answer],
    [qq{<|function=stay_silent|>{"reason": "x"}\n$answer\n<|function=save_note|>{"nick": "mateu", "content": "y"}|>} => $answer],
    # Braces, |> and escapes inside JSON strings.
    [qq~<|function=stay_silent|>{"reason": "he said {hi} |> ok \\" }"}|>\n$answer~ => $answer],
    # Neighbouring steps before it.
    [qq{Thought: thinking\n<|function=stay_silent|>{"reason": "x"}|>} => ''],
    [q{<think>hmm</think><|function=stay_silent|>{"reason": "x"}|>} => ''],
    [qq{no output\n<|function=stay_silent|>{"reason": "x"}|>} => ''],
    [q{  <|function=stay_silent|>{"reason": "x"}|>} => ''],
    [qq{<|function=stay_silent|>{"reason": "x"}|>\r\n$answer} => $answer],
  );
  for my $case (@changed) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'stripped: ' . $show->($input));
  }
};

subtest '148/AC-2: code, other <|...|> text and plain replies give what they gave before' => sub {
  my @pinned = (
    [q{GLM sometimes prints `<|function=stay_silent|>{...}|>` instead of calling the tool.}
      => q{GLM sometimes prints `<|function=stay_silent|>{...}|>` instead of calling the tool.}],
    [qq{```\n<|function=stay_silent|>{"reason": "x"}|>\n```} => qq{```\n<|function=stay_silent|>{"reason": "x"}|>\n```}],
    ['mateu: the template uses <|im_end|> and <|pad|> tokens.' => 'mateu: the template uses <|im_end|> and <|pad|> tokens.'],
    ['mateu: all good down here.' => 'mateu: all good down here.'],
    ['x = function(y) { return y }' => 'x = function(y) { return y }'],
    ["mateu: stay_silent\n$reason\n$answer" => "mateu: stay_silent\n$reason\n$answer"],
    ["status: stay_silent\n$reason\n$answer" => "status: stay_silent\n$reason\n$answer"],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

# #154: code spans are found in one pass over the backtick runs. These pin
# main's spans for the edge cases (values measured on main, d2514b4).
subtest '154/AC-2: code spans are the same as before' => sub {
  my @pinned = (
    ['`<@mateu>` and ``<@mateu>`` and <@mateu>' => '`<@mateu>` and ``<@mateu>`` and mateu'],
    # A run after a backslash doesn't open a span, but it may close one.
    ['\`<@mateu>` <@mateu>`' => '\`mateu` <@mateu>`'],
    ['`a\` <@mateu>' => '`a\` mateu'],
    # A run pairs only with the next run of exactly its length.
    ['`` a ` <@mateu> b ``` <@mateu>' => '`` a ` mateu b ``` mateu'],
    ['``x`` `y` ``z`` <@mateu>' => '``x`` `y` ``z`` mateu'],
    # A span may cross a line break.
    ["`a\n<mateu> b` <\@mateu>" => "`a\n<mateu> b` mateu"],
    # Runs of rising length have no partner, so they stay as text.
    [join('', map { ('`' x $_) . ' <@mateu> ' } 1 .. 12) => join(' ', map { ('`' x $_) . ' mateu' } 1 .. 12)],
  );
  for my $case (@pinned) {
    my ($input, $expected) = @{$case};
    is($nicked->($input), $expected, 'unchanged: ' . $show->($input));
  }
};

done_testing;
