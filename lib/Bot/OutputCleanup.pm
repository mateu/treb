package Bot::OutputCleanup;

use strict;
use warnings;

use Exporter 'import';
use HTML::Entities ();
use Encode ();

our @EXPORT_OK = qw(
  repair_mojibake_text
  mojibake_repair_message
  clean_text_for_irc
  normalize_silence_intent_text
  is_silence_intent_output
  is_non_substantive_output
  cleanup_log_preview
  cleanup_change_message
  cleanup_empty_message
);

# A character whose UTF-8 bytes were read as Latin-1 turns into a run of
# characters in U+0080-U+00FF: a lead (U+00C2-U+00F4) and one to three
# continuation characters (U+0080-U+00BF). Written with escapes only, so the
# file's encoding can't change what the pattern matches.
my $GARBLED_SEQUENCE = qr/[\x{C2}-\x{DF}][\x{80}-\x{BF}]|[\x{E0}-\x{EF}][\x{80}-\x{BF}]{2}|[\x{F0}-\x{F4}][\x{80}-\x{BF}]{3}/;

# Text garbled twice needs a second pass; a third is a safety margin.
my $MAX_REPAIR_PASSES = 3;

# Repairs each garbled sequence on its own, but only in text that shows a sure
# sign of garbling (_looks_garbled), so clean text is never touched. With an
# array reference as the second argument, each repair is pushed onto it as
# [garbled, repaired], and text whose collector already holds a repair counts
# as garbled: a reply repaired once stays garbled when HTML entities reveal more.
sub repair_mojibake_text {
  my ($text, $repairs) = @_;
  return $text unless defined $text && length $text;
  my $known_garbled = $repairs && @{$repairs} ? 1 : 0;
  for (1 .. $MAX_REPAIR_PASSES) {
    last unless $known_garbled || _looks_garbled($text);
    my $changed = 0;
    $text =~ s{($GARBLED_SEQUENCE)}{
      my $sequence = $1;
      my $char = _decode_sequence($sequence);
      if (defined $char) {
        push @{$repairs}, [ $sequence, $char ] if $repairs;
        $changed++;
      }
      defined $char ? $char : $sequence;
    }ge;
    last unless $changed;
  }
  return $text;
}

# The character a garbled sequence stands for, or undef unless its bytes are
# strictly valid UTF-8 (no overlongs, surrogates or values above U+10FFFF).
sub _decode_sequence {
  my ($sequence) = @_;
  my $bytes = Encode::encode('latin1', $sequence);
  return eval { Encode::decode('UTF-8', $bytes, Encode::FB_CROAK) };
}

# Sure signs of garbling: a C1 control character, which never belongs in a
# chat line, or a valid sequence that is three or four characters long or
# starts with U+00C2 or U+00C3. Clean text with a legitimate pair such as
# U+00DF U+00AB shows none of them.
sub _looks_garbled {
  my ($text) = @_;
  return 1 if $text =~ /[\x{80}-\x{9F}]/;
  while ($text =~ /($GARBLED_SEQUENCE)/g) {
    my $sequence = $1;
    next unless length($sequence) >= 3 || $sequence =~ /\A[\x{C2}\x{C3}]/;
    return 1 if defined _decode_sequence($sequence);
  }
  return 0;
}

# The log line for the repairs one reply needed, naming the tools called in
# that turn. Code points only, never the garbled characters themselves.
sub mojibake_repair_message {
  my ($label, $repairs, $tools) = @_;
  return undef unless $repairs && @{$repairs};
  my $shown_max = 8;
  my @shown = @{$repairs} > $shown_max ? @{$repairs}[0 .. $shown_max - 1] : @{$repairs};
  my $code_points = sub { join ' ', map { sprintf 'U+%04X', ord } split //, $_[0] };
  my $list = join ', ', map { $code_points->($_->[0]) . ' -> ' . $code_points->($_->[1]) } @shown;
  $list .= ' (+' . (@{$repairs} - @shown) . ' more)' if @{$repairs} > @shown;
  my %seen;
  my @names = grep { defined && !$seen{$_}++ } @{ $tools || [] };
  return sprintf 'Cleanup[%s] repaired %d sequence%s (UTF-8 read as Latin-1): %s | tools this turn: %s',
    $label, scalar @{$repairs}, (@{$repairs} == 1 ? '' : 's'), $list, (@names ? join(', ', @names) : 'none');
}

# An optional array reference collects any mojibake repairs, as for
# repair_mojibake_text, so a caller can log repairs that entity decoding exposed.
sub clean_text_for_irc {
  my ($text, $repairs) = @_;
  return '' unless defined $text;

  $text = HTML::Entities::decode_entities($text);
  $text = repair_mojibake_text($text, $repairs);

  $text =~ s/\r//g;
  $text =~ s/\x{00A0}/ /g;
  $text =~ s/[\x{2018}\x{2019}]/'/g;
  $text =~ s/[\x{201C}\x{201D}]/"/g;
  $text =~ s/[\x{2013}\x{2014}]/ - /g;
  $text =~ s/\x{2026}/.../g;
  $text =~ s/[\x{00B7}\x{2022}]/ - /g;
  $text =~ s/\n[ ]+/\n/g;
  $text =~ s/[ \t]+/ /g;
  $text =~ s/ *\n */\n/g;
  $text =~ s/\n{3,}/\n\n/g;
  $text =~ s/^\s+|\s+$//g;

  return $text;
}

sub normalize_silence_intent_text {
  my ($text) = @_;
  return '' unless defined $text;

  $text =~ s/^\s+|\s+$//g;
  return '' unless length $text;

  my $prev = '';
  my $i = 0;
  while ($text ne $prev && $i++ < 4) {
    $prev = $text;
    $text =~ s/^\s*<(?:success|error|output|response)\b[^>]*>\s*(.*?)\s*<\/(?:success|error|output|response)>\s*$/$1/is;
    $text =~ s/^\s*(?:success|error|result|status)\s*:\s*//i;
    $text =~ s/^\s+|\s+$//g;
  }

  return $text;
}

sub is_silence_intent_output {
  my ($text) = @_;
  return 0 unless defined $text;

  my $normalized = normalize_silence_intent_text($text);
  return 0 unless length $normalized;
  return 0 if length($normalized) > 200;

  my $lc = lc $normalized;
  $lc =~ s/\s+/ /g;

  return 0 if $lc =~ /https?:\/\//;
  return 0 if $lc =~ /\b(?:because|since|when|while|after|before|if|but|however|except|unless|for example)\b/;

  return 1 if $lc =~ /^\(?\s*no (?:output|message)\s*\)?[.!?\x{2026} ]*$/;
  return 1 if $lc =~ /^\(?\s*(?:no|empty) response(?: needed)?(?:\s*[-:]\s*(?:staying silent\.?|silent))?\s*\)?[.!?\x{2026} ]*$/;
  return 1 if $lc =~ /^(?:no response needed|nothing to add|nothing further|no comment)(?:\b.*)?[.!?\x{2026} ]*$/;
  return 1 if $lc =~ /^stay silent chosen\.?(?: no message sent\.?)?$/;
  return 1 if $lc =~ /^(?:i(?: am|'m)?\s+)?(?:stay(?:ing)?|remain(?:ing)?|keep(?:ing)?|choose|chose)\s+(?:silent|quiet|to stay silent|to remain silent|not to respond)(?:\b.*)?[.!?\x{2026} ]*$/;
  return 1 if $lc =~ /^(?:bot|assistant|i)\s+(?:chose|choose|chooses|is choosing)\s+(?:silence|to stay silent|not to respond)(?:\b.*)?[.!?\x{2026} ]*$/;
  return 1 if $lc =~ /^(?:just\s+)?(?:observing|listening|waiting|lurking|standing by)(?:\b.*)?[.!?\x{2026} ]*$/;

  if (
    $lc =~ /\b(?:silent|silence|quiet|no output|no response|no reply|no message sent|not to respond|nothing to add|nothing further|no comment|staying silent|remaining quiet|stay silent chosen|sits this out)\b/
    && $lc !~ /\b(?:error|failed|fix|bug|issue|todo|next|run|command|path|file|test|result|output:)\b/
    && $lc !~ /[0-9]{2,}/
  ) {
    return 1;
  }

  return 0;
}

sub is_non_substantive_output {
  my ($text) = @_;
  return 1 unless defined $text;

  my $orig = $text;
  $text =~ s/^\s+|\s+$//g;
  return 1 unless length $text;

  my $lc = lc $text;
  $lc =~ s/\s+/ /g;

  return 1 if $lc =~ /^(?:ok|okay|kk|noted|understood|got it|roger|sure|fine|yep|yeah|\.{3}|\x{2026}|\.)$/;
  return 1 if $lc =~ /^\((?:[^()]|\([^)]*\)){0,120}\)$/ && $lc !~ /[a-z0-9].*[a-z0-9].*[a-z0-9]/;
  return 1 if $lc =~ /^(?:\*.*\*|_.*_)$/ && length($lc) < 80;
  return 1 if $lc =~ /^\(?\s*silent\s*[-:]/;
  return 1 if $lc =~ /^end_turn:\s*$/;
  return 1 if $lc =~ /^system \(untrusted\): no response needed\.$/;
  return 1 if $lc =~ /^system \(untrusted\): \[you were silent\. no response was needed\.\]$/;
  return 1 if $lc =~ /^system \(untrusted\):/;
  return 1 if $lc =~ /^system:\s*(?:stop further tool use until new messages arrive\.|you see messages from burt_bot in \#mateu-test\. do not reply to this system message\.|you will now receive messages\. stay quiet unless directly addressed\.)$/;
  return 1 if $lc =~ m{^<success>\s*bot chose silence\.\s*</success>$};
  return 1 if $lc =~ /^success:\s*bot chose silence\.?$/;
  return 1 if is_silence_intent_output($text);
  return 1 if $lc =~ /^\[no response needed\s*-\s*i chose silence\]$/;
  return 1 if $lc =~ /doesn't require a response from me/ && $lc =~ /lurking quietly|banter unprompted|housemate/;
  return 1 if $lc =~ /^i'?ll stay quiet(?:\b| here\.)/;
  return 1 if $lc =~ /not my moment to jump in/;
  return 1 if $lc =~ /^\(i respected her choice\.\)$/;
  return 1 if $lc =~ /^\(still respecting it\)$/;
  return 1 if $lc =~ /^\*system\* .*staying silent/;
  return 1 if $lc =~ /^\*system\* .*still just observing/;
  return 1 if $lc =~ /\b(?:bot-to-bot banter|no human involved|continuing .* without human involvement|staying quiet|remain(?:ing)? quiet|stays quiet|stays silent|without comment|notes the pattern|not speaking)\b/ && length($lc) < 240;
  return 1 if $lc =~ /^(?:silently|quietly|softly|calmly|gently|watchfully|wordlessly|still|silent|quiet)\b/ && length($lc) < 120;
  return 1 if $lc =~ /\b(?:watch(?:ing)?|listen(?:ing)?|lurking|observ(?:e|ing)|waiting|standing by)\b/ && length($lc) < 120 && $lc !~ /https?:\/\//;
  return 1 if $lc =~ /^(?:i(?: am|'m)? )?(?:stay(?:ing)?|remain(?:ing)?|keep(?:ing)?)\s+(?:silent|quiet)(?:\b.*)?[.!?\x{2026} ]*$/ && length($lc) < 120;
  return 1 if $lc =~ /^(?:just )?(?:observing|listening|waiting|lurking|standing by)(?:\b.*)?[.!?\x{2026} ]*$/ && length($lc) < 120;
  return 1 if $lc =~ /^\(?(?:quietly|silently|softly|watchfully)\s+(?:listen(?:s|ing)?|observe(?:s|ing)?|lurk(?:s|ing)?|wait(?:s|ing)?)\b.*\)?[.!?\x{2026} ]*$/ && length($lc) < 160;
  return 1 if $lc =~ /^(?:no response needed|nothing to add|nothing further|no comment)(?:\b.*)?[.!?\x{2026} ]*$/ && length($lc) < 120;
  return 1 if $lc =~ /\b(?:rafters|tuning|humming|ambient|background)\b/ && length($lc) < 120;
  return 1 if $lc =~ /\battic\b/ && $lc =~ /\b(?:silence|silent|quiet|peace|stillness|holds? its peace)\b/ && length($lc) < 160;
  return 1 if $lc =~ /^(?:\(?\s*)?(?:silence from the attic|the attic holds its peace)(?:\s*\)?)?[.!\x{2026} ]*$/;
  return 1 if $lc =~ /\btreehouse\b/ && $lc =~ /\b(?:silence|silent|quiet|peace|stillness|holds? its peace)\b/ && length($lc) < 160;
  return 1 if $lc =~ /^\(?\s*(?:pause|silence|quiet|stillness|listening)\s*\)?[.!\x{2026} ]*$/;
  return 1 if $orig !~ /[A-Za-z0-9]/;

  return 0;
}

sub cleanup_log_preview {
  my ($text) = @_;
  return '' unless defined $text;
  $text =~ s/[\r\n\t]+/ /g;
  $text =~ s/\s{2,}/ /g;
  $text =~ s/^\s+|\s+$//g;
  $text = substr($text, 0, 120) . '...' if length($text) > 120;
  return $text;
}

sub cleanup_change_message {
  my ($label, $before, $after) = @_;
  $before = '' unless defined $before;
  $after  = '' unless defined $after;
  return undef if $before eq $after;
  my $before_preview = cleanup_log_preview($before);
  my $after_preview  = cleanup_log_preview($after);
  return sprintf(
    'Cleanup[%s] len=%d -> %d | before="%s" | after="%s"',
    $label,
    length($before),
    length($after),
    $before_preview,
    $after_preview,
  );
}

sub cleanup_empty_message {
  my ($before, $after) = @_;
  $before = '' unless defined $before;
  $after  = '' unless defined $after;
  my $before_preview = cleanup_log_preview($before);
  my $after_preview  = cleanup_log_preview($after);
  return sprintf(
    'Cleanup collapsed to empty len=%d -> %d | before="%s" | after="%s"',
    length($before),
    length($after),
    $before_preview,
    $after_preview,
  );
}

1;
