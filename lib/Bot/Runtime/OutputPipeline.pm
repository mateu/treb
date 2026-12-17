package Bot::Runtime::OutputPipeline;

use strict;
use warnings;

use Exporter 'import';
use Bot::OutputCleanup qw(normalize_silence_intent_text is_silence_intent_output repair_mojibake_text mojibake_repair_message);

our @EXPORT_OK = qw(clean_ai_output);

# Tool names whose printed lines and <tags> the cleanup removes or reads. Kept
# to these on purpose: the registered tools (Bot::Runtime::MCPServer,
# Bot::Runtime::Reminders) include more, and adding one here changes what goes
# out. t/runtime_output_pipeline.t checks each is still a registered tool.
our @ECHOED_TOOL_NAMES = qw(
  save_note recall_notes update_note delete_note recall_history stay_silent
  set_alarm list_alarms cancel_alarm whois send_private_message
);
my $tool_names = join '|', @ECHOED_TOOL_NAMES;

sub clean_ai_output {
  my (%args) = @_;
  my $self = $args{self} or die 'clean_ai_output requires self';
  my $text = $args{text} // '';
  my $prefix = $args{log_prefix} // '';

  # The bot's own nick or short alias, and a tool-result label, either of which
  # may lead a tool-name, silence-marker or Reason: line below.
  my $own_nick = $self->can('get_nickname') ? ($self->get_nickname // '') : '';
  (my $short_nick = $own_nick) =~ s/(?:_bot|_agent)\z//i;
  my $nick_re = join '|', map { quotemeta } grep { length } ($own_nick, $short_nick);
  my $nick_lead = length $nick_re ? qr/(?:(?:$nick_re)[ \t]*[:,][ \t]*)?/i : qr//;
  my $label = qr/(?:(?:status|success|result)[ \t]*:[ \t]*)?/i;
  # A tool-name line may also have the * of "*stay_silent*" after the nick.
  my $tool_lead = length $nick_re ? qr/(?:(?:$nick_re)[ \t]*[:,][ \t]*(?:\*[ \t]*)?)?/i : qr//;
  # Words that mark a leaked stay_silent reason (its argument printed as text).
  my $reason_words = qr/not addressed|bot-to-bot|not a human|no human|no question|stay(?:ing)? (?:silent|quiet)|banter|not my (?:moment|place)|noise/i;
  my $before_strip = $text;
  # Reasoning blocks. One at the start of a line, or right after an address
  # ("mateu: <think>...</think>"), goes with all the whitespace after it, so
  # the address and the answer stay on one line. One after other text on its
  # line goes with the spaces, tabs and U+00A0 after it only, so the next line
  # isn't joined onto that text.
  my $strip_blocks = sub {
    my ($tags) = @_;
    my $block = qr/<($tags)\b[^>]*>.*?<\/\g{-1}>/si;
    1 while $text =~ s/^([^\S\n]*(?:[^\s:,]+[:,]\h*)*)$block\s*/$1/m;
    $text =~ s/$block\h*//g;
  };
  $strip_blocks->('think|thinking');
  $text =~ s/^\s*(?:Thought|Reasoning|Chain[ -]?of[ -]?Thought|Internal Reasoning)\s*:\s*.*?(?=^\S|\z)//gims;
  # Some models print the stay_silent tool's `reason` argument as plain text instead of calling the tool.
  $strip_blocks->('reason');
  $text =~ s/<reason\b[^>]*>.*\z//gsi;
  if ($text =~ /<\/reason>/i
      || ($text =~ /\A\s*reason\s*:/i && length($text) < 400
          && $text =~ $reason_words)) {
    $text = '';
  }
  # The same reply behind the bot's own nick, a <nick> tag or a tool-result
  # label (also as a <success>-style tag) is judged here as it would be without
  # that lead, on the same text and length, but dropped only below, once it's
  # clear no marker line is beside it.
  my $nick_tag = length $nick_re ? qr/<\s*\@?\s*(?:$nick_re)\s*>:?\s*/i : qr/(?!)/;
  my $nick_word = length $nick_re ? qr/(?:$nick_re)[ \t]*[:,][ \t]*/i : qr/(?!)/;
  my $label_lead = qr/(?:(?:status|success|result)[ \t]*:[ \t]*|<\s*(?:status|success|result)\s*>\s*)/i;
  my $lead_reason = $text =~ /\A\s*((?:$nick_word|$nick_tag)$label_lead?|$label_lead)reason\s*:/i
      && length($text) - length($1) < 400 && $text =~ $reason_words;
  $self->_log_cleanup_change($prefix . 'strip_reasoning', $before_strip, $text);

  # Every model reply passes here. Garbled characters are repaired once the
  # discarded reasoning is gone (it mustn't mark the answer as garbled) and
  # before the patterns below, so they see real characters (a garbled ellipsis
  # becomes U+2026). The normalize step repairs again after decoding HTML
  # entities, into the same collector, and one log line names all repairs with
  # the turn's tools.
  my @repairs;
  $text = repair_mojibake_text($text, \@repairs);

  my $before_markup = $text;
  # Printed tool calls and angle-bracket tags, with code fences and code spans
  # (CommonMark-style) set aside first and put back unchanged.
  $text = _with_code_set_aside($text, sub {
    my ($prose) = @_;
    $prose = _strip_printed_tool_calls($prose);
    return _rewrite_nick_tags($prose, $nick_re);
  });
  # Tool-name lines, also with the bot's own nick in front. A printed
  # stay_silent line is a silence marker for the reason removal below.
  my $silence_tool_line = $text =~ /^\*?\s*${tool_lead}stay_silent\b/m;
  $text =~ s/^\*?\s*${tool_lead}(?:$tool_names)\b[^\n]*\n?//mg;
  $text =~ s/^\s*end_turn:\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*\[You were silent\. No response was needed\.\]\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*No response needed\.\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*[^\n]*\n?//img;
  $text =~ s/^\s*system\s*:\s*System\s*\(untrusted\)\s*:[^\n]*(?:<\/system>)?\s*\n?//img;
  $text =~ s/^\s*system\s*:\s*(?:Stop further tool use until new messages arrive\.|You see messages from burt_bot in \#mateu-test\. Do not reply to this system message\.|You will now receive messages\. Stay quiet unless directly addressed\.)\s*\n?//img;
  # Silence-marker lines. Each may start with the bot's own nick ("burt_bot:
  # no output") or a tool-result label ("status: no output"), either of which
  # goes with the marker. Whitespace after a marker stays on its line, so an
  # indented repeat is still at a line start for the next match, and CRLF ends
  # a line.
  my $lead = qr/^\s*$nick_lead$label/im;
  my $before_markers = $text;
  $text =~ s/${lead}I stayed silent\b[^\n]*\n?//img;
  $text =~ s/${lead}I am staying silent\b[^\n]*\n?//img;
  $text =~ s/${lead}\((?:No|Empty) response(?: needed)?\s*[-:]\s*(?:staying silent\.?|silent)\)[ \t]*\r?\n?//img;
  $text =~ s/${lead}\(?\s*no (?:output|message)\s*\)?[.!?\x{2026}\h]*\r?(?:\n|\z)//img;
  $text =~ s/${lead}\[No response needed\s*-\s*I chose silence\][ \t]*\r?\n?//img;
  $text =~ s/${lead}[^\n]*doesn't require a response from me\.[^\n]*\n?//img;
  $text =~ s/${lead}[^\n]*we don't banter unprompted\.[^\n]*\n?//img;
  $text =~ s/${lead}[^\n]*I'll continue lurking quietly\.?[ \t]*\r?\n?//img;
  $text =~ s/${lead}I'll stay quiet[^\n]*\n?//img;
  $text =~ s/${lead}[^\n]*Not my moment to jump in\.?[ \t]*\r?\n?//img;
  $text =~ s/${lead}\(I respected her choice\.\)[ \t]*\r?\n?//img;
  $text =~ s/${lead}\(still respecting it\)[ \t]*\r?\n?//img;
  # A bare *system* line keeps main's \s*, so a *system* marker continued on
  # the next line still matches; with a nick or label in front it stays on
  # its own line, so the new prefixes never take a separate sentence along.
  $text =~ s/(?:^\s*\*system\*\s*|${lead}\*system\*)[^\n]*staying silent[^\n]*\n?//img;
  $text =~ s/(?:^\s*\*system\*\s*|${lead}\*system\*)[^\n]*still just observing[^\n]*\n?//img;
  # The stay_silent result echoed as text. The markup step above turned a
  # <success> tag into "success:" at the start of a line, which the lead's
  # label takes, and into a bare "success" after an indent or a nick, which
  # counts only with the closing tag that shows a tag was there.
  $text =~ s/${lead}(?:success[ \t]*Bot chose silence\.?[ \t]*<\/success>|Bot chose silence\.?(?:[ \t]*<\/success>)?)[ \t]*\r?(?:\n|\z)//img;
  # A line starting with "Reason:" beside a marker line is the reason for that
  # silence (stay_silent's argument printed as text), so it goes with the
  # markers instead of out to IRC. It may carry the same nick and label as a
  # marker line; whitespace stays on its line. A printed stay_silent line
  # counts as a marker here.
  $text =~ s/^[ \t]*$nick_lead${label}reason[ \t]*:[^\n]*\n?//img if $text ne $before_markers || $silence_tool_line;
  # A reply flagged above as a leaked reason behind a lead goes, unless a marker
  # was stripped or the Reason: removal already took the reason line (beside a
  # marker or a stay_silent line, #132, #137): then the answer goes out.
  $text = '' if $lead_reason && $text eq $before_markers;
  # Judge the reply as silence only once the marker lines above are gone, so
  # what remains is treated as if the model had sent it alone: a real answer
  # next to a marker goes out, silence or narration next to one doesn't.
  my $normalized_silence = normalize_silence_intent_text($text);
  if (length($normalized_silence) && is_silence_intent_output($normalized_silence)) {
    $text = '';
  }
  $text =~ s/^\s+//;
  # Trailing ASCII whitespace only (/a): a garbled character hidden behind HTML
  # entities can end in U+00A0 or U+0085, which \s also matches in decoded text,
  # and the normalize step's repair must see it whole (none can start with one).
  # The normalize step trims the rest.
  $text =~ s/\s+$//a;
  # Models sometimes address themselves ("burt_bot: mateu: hi"); drop a leading own-nick prefix.
  if (length $nick_re) {
    $text =~ s/^[ \t]*(?:$nick_re)[ \t]*[:,][ \t]*(?=\S)//img;
  }
  $self->_log_cleanup_change($prefix . 'strip_markup', $before_markup, $text);

  my $before_normalize = $text;
  $text = $self->_clean_text_for_irc($text, \@repairs) if defined $text;
  $self->_log_cleanup_change($prefix . 'normalize_text', $before_normalize, $text);
  $self->info(mojibake_repair_message($prefix . 'repair_mojibake', \@repairs, $self->{_turn_tool_names})) if @repairs;

  return $text;
}

# Fenced code blocks (``` or ~~~ indented at most three spaces, closed by a run
# of the same character at least as long, or the end of the reply) and code
# spans (a run of backticks, not after a backslash, closed by a run of the same
# length) are replaced by placeholders, $edit runs on the rest, and the code
# goes back unchanged. A reply that already contains the placeholder characters
# is edited without setting code aside.
sub _with_code_set_aside {
  my ($text, $edit) = @_;
  my @code;
  my $protect = $text !~ /[\x{E000}-\x{E003}]/;
  if ($protect) {
    my $out = '';
    while ($text =~ /\G(.*?)^( {0,3}(`{3,}|~{3,})[^\n]*(?:\n|\z))/gcms) {
      my ($before, $open, $run) = ($1, $2, $3);
      # A backtick fence's info string can't hold a backtick (that line is a span).
      if (substr($run, 0, 1) eq '`' && $open =~ /\A {0,3}`++[^\n]*`/) {
        $out .= $before . $open;
        next;
      }
      my $ch = substr($run, 0, 1);
      my $len = length $run;
      my $close = $ch eq '`' ? qr/^ {0,3}`{$len,}\h*\r?(?:\n|\z)/m : qr/^ {0,3}~{$len,}\h*\r?(?:\n|\z)/m;
      my $rest_start = pos $text;
      my $block = $open;
      if (substr($text, $rest_start) =~ /\A(.*?)($close)/s) {
        $block .= $1 . $2;
        pos($text) = $rest_start + length($1) + length($2);
      } else {
        $block .= substr($text, $rest_start);
        pos($text) = length $text;
      }
      my $nl = $block =~ s/(\r?\n)\z// ? $1 : '';
      push @code, $block;
      $out .= $before . "\x{E002}" . $#code . "\x{E003}" . $nl;
    }
    $out .= substr($text, pos($text) // 0);
    $text = $out;
    $text = _set_spans_aside($text, \@code);
  }
  $text = $edit->($text);
  # A fence inside a span comes back with the span, so restore until none are left.
  1 while $protect && $text =~ s/[\x{E000}\x{E002}](\d+)[\x{E001}\x{E003}]/$code[$1]/g;
  return $text;
}

# Code spans: a run of backticks, not after a backslash, closed by the next run
# of exactly the same length (one after a backslash may close). Runs inside a
# span are part of it; a run with no partner stays as text. Each span goes to
# @$code and leaves a placeholder. One pass over the runs, so a reply full of
# unmatched runs costs no more than any other.
sub _set_spans_aside {
  my ($text, $code) = @_;
  return $text unless $text =~ /`[^`]/;
  my (@start, @length, %by_length);
  while ($text =~ /`+/g) {
    push @start, $-[0];
    push @length, $+[0] - $-[0];
    push @{ $by_length{ $length[-1] } }, $#start;
  }
  my %next;    # run index => index of the next run of the same length
  for my $list (values %by_length) {
    $next{ $list->[$_] } = $list->[$_ + 1] for 0 .. $#$list - 1;
  }
  my ($out, $done) = ('', 0);
  for my $i (0 .. $#start) {
    my $partner = $next{$i};
    next if !defined $partner || $start[$i] < $done
      || ($start[$i] && substr($text, $start[$i] - 1, 1) eq '\\');
    my $end = $start[$partner] + $length[$i];
    push @$code, substr($text, $start[$i], $end - $start[$i]);
    $out .= substr($text, $done, $start[$i] - $done) . "\x{E000}" . $#$code . "\x{E001}";
    $done = $end;
  }
  return $out . substr($text, $done);
}

# A tool call printed as text instead of made (<|function=stay_silent|>{...}|>,
# <function=save_note>{...}</function>). Its arguments, a JSON object or with
# none the rest of the line, never go out; the closer may be missing. Only
# addresses or a label ("mateu: ", "burt_bot: ", "status: ") before it on its
# line go with it, as they do with a silence marker. A printed stay_silent call
# becomes a stay_silent line of its own, which the tool-name line removal in
# clean_ai_output reads as a silence marker; any other printed call goes.
my $json_object = qr/(?<obj>\{(?:[^{}"]++|"(?:[^"\\]++|\\.)*+"|(?&obj))*+\})/s;
my $printed_tool_call = qr{
  (                                        # 1: addresses or a label alone before it
    ^[ \t]* (?: [^\s:,<]+ [ \t]* [:,] [ \t]* )*
  )?
  <\|? \s* (?i:function) \s* = \s* (\w+) \s* \|?>   # 2: <|function=NAME|> or <function=NAME>
  (?:
    \s* $json_object \s*                   # arguments as a JSON object
    (?: <\|? \s* / \s* (?i:function) \s* \|?> | \|> )?   # optional closer
  | [^\n]*                                 # or no object: the rest of the line
  )
  \h*
}mx;

sub _strip_printed_tool_calls {
  my ($text) = @_;
  $text =~ s{$printed_tool_call}{lc($2) eq 'stay_silent' ? (defined $1 ? '' : "\n") . "stay_silent\n" : ''}ge;
  return $text;
}

# Angle-bracket tags. A <nick> tag at a line start, indented or not, is an
# IRC-style address and becomes "nick: " (the indent goes too). Mid-line, only
# <@nick>, the bot's own nick, and a tool-name or tool-result tag not glued to
# a word (<stay_silent>, <success>, <output>... which later steps read) lose
# their brackets, so text such as $d=<F>, <STDIN>, Map<String> or
# Result<Status> goes out as written.
my $tool_result_words = 'success|status|result|output|error|response';
sub _rewrite_nick_tags {
  my ($text, $nick_re) = @_;
  $text =~ s/^\h*<\s*\@?\s*(\w+)\s*>:?\s*/$1: /mg;
  my $own = length $nick_re ? qr/(?i:$nick_re)/ : qr/(?!)/;
  my $echo = qr/(?i:$tool_result_words|$tool_names)/;
  $text =~ s/<\s*\@\s*(\w+)\s*>|<\s*($own)\s*>|(?<!\w)<\s*($echo)\s*>/$1 \/\/ $2 \/\/ $3/ge;
  return $text;
}
1;
