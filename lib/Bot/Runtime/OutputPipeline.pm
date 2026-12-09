package Bot::Runtime::OutputPipeline;

use strict;
use warnings;

use Exporter 'import';
use Bot::OutputCleanup qw(normalize_silence_intent_text is_silence_intent_output repair_mojibake_text mojibake_repair_message);

our @EXPORT_OK = qw(clean_ai_output);

sub clean_ai_output {
  my (%args) = @_;
  my $self = $args{self} or die 'clean_ai_output requires self';
  my $text = $args{text} // '';
  my $prefix = $args{log_prefix} // '';

  my $before_strip = $text;
  $text =~ s/<think\b[^>]*>.*?<\/think>\s*//gsi;
  $text =~ s/<thinking\b[^>]*>.*?<\/thinking>\s*//gsi;
  $text =~ s/^\s*(?:Thought|Reasoning|Chain[ -]?of[ -]?Thought|Internal Reasoning)\s*:\s*.*?(?=^\S|\z)//gims;
  # Some models print the stay_silent tool's `reason` argument as plain text instead of calling the tool.
  $text =~ s/<reason\b[^>]*>.*?<\/reason>\s*//gsi;
  $text =~ s/<reason\b[^>]*>.*\z//gsi;
  if ($text =~ /<\/reason>/i
      || ($text =~ /\A\s*reason\s*:/i && length($text) < 400
          && $text =~ /not addressed|bot-to-bot|not a human|no human|no question|stay(?:ing)? (?:silent|quiet)|banter|not my (?:moment|place)|noise/i)) {
    $text = '';
  }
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
  $text =~ s/^<\s*\@?\s*(\w+)\s*>:?\s*/$1: /mg;
  $text =~ s/<\s*\@?\s*(\w+)\s*>/$1/g;
  $text =~ s/^\*?\s*(save_note|recall_notes|update_note|delete_note|recall_history|stay_silent|set_alarm|list_alarms|cancel_alarm|whois|send_private_message)\b[^\n]*\n?//mg;
  $text =~ s/^\s*end_turn:\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*\[You were silent\. No response was needed\.\]\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*No response needed\.\s*\n?//img;
  $text =~ s/^\s*System\s*\(untrusted\)\s*:\s*[^\n]*\n?//img;
  $text =~ s/^\s*system\s*:\s*System\s*\(untrusted\)\s*:[^\n]*(?:<\/system>)?\s*\n?//img;
  $text =~ s/^\s*system\s*:\s*(?:Stop further tool use until new messages arrive\.|You see messages from burt_bot in \#mateu-test\. Do not reply to this system message\.|You will now receive messages\. Stay quiet unless directly addressed\.)\s*\n?//img;
  my $before_markers = $text;
  $text =~ s/^\s*I stayed silent\b[^\n]*\n?//img;
  $text =~ s/^\s*I am staying silent\b[^\n]*\n?//img;
  $text =~ s/^\s*\((?:No|Empty) response(?: needed)?\s*[-:]\s*(?:staying silent\.?|silent)\)\s*\n?//img;
  $text =~ s/^\s*\(?\s*no (?:output|message)\s*\)?[.!?\x{2026} ]*(?:\n|\z)//img;
  $text =~ s/^\s*\[No response needed\s*-\s*I chose silence\]\s*\n?//img;
  $text =~ s/^\s*[^\n]*doesn't require a response from me\.[^\n]*\n?//img;
  $text =~ s/^\s*[^\n]*we don't banter unprompted\.[^\n]*\n?//img;
  $text =~ s/^\s*[^\n]*I'll continue lurking quietly\.?\s*\n?//img;
  $text =~ s/^\s*I'll stay quiet[^\n]*\n?//img;
  $text =~ s/^\s*[^\n]*Not my moment to jump in\.?\s*\n?//img;
  $text =~ s/^\s*\(I respected her choice\.\)\s*\n?//img;
  $text =~ s/^\s*\(still respecting it\)\s*\n?//img;
  $text =~ s/^\s*\*system\*\s*[^\n]*staying silent[^\n]*\n?//img;
  $text =~ s/^\s*\*system\*\s*[^\n]*still just observing[^\n]*\n?//img;
  # A line starting with "Reason:" beside a marker line is the reason for that
  # silence (stay_silent's argument printed as text), so it goes with the
  # markers instead of out to IRC.
  $text =~ s/^[ \t]*reason[ \t]*:[^\n]*\n?//img if $text ne $before_markers;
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
  my $own_nick = $self->can('get_nickname') ? ($self->get_nickname // '') : '';
  if (length $own_nick) {
    (my $short = $own_nick) =~ s/(?:_bot|_agent)\z//i;
    my $nick_re = join '|', map { quotemeta } grep { length } ($own_nick, $short);
    $text =~ s/^[ \t]*(?:$nick_re)[ \t]*[:,][ \t]*(?=\S)//img;
  }
  $self->_log_cleanup_change($prefix . 'strip_markup', $before_markup, $text);

  my $before_normalize = $text;
  $text = $self->_clean_text_for_irc($text, \@repairs) if defined $text;
  $self->_log_cleanup_change($prefix . 'normalize_text', $before_normalize, $text);
  $self->info(mojibake_repair_message($prefix . 'repair_mojibake', \@repairs, $self->{_turn_tool_names})) if @repairs;

  return $text;
}

1;
