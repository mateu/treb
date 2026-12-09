package Bot::Runtime::UnicodeLookup;
# ABSTRACT: Exact Unicode facts for the unicode_lookup tool
use strict;
use warnings;
use charnames ();
use Unicode::UCD ();

# Facts come from the Perl core Unicode tables, never from the model's memory.
our $MAX_ITEMS = 64;

our $ABOVE_MAX = 'is above U+10FFFF, the last Unicode code point';

our $USAGE = 'unicode_lookup needs exactly one of: text (the characters to identify), '
  . 'codepoints (like U+169B or 0x1F600, separated by commas or spaces) '
  . 'or name (an exact Unicode character name such as OGHAM LETTER UATH).';

# Categories whose characters are never echoed raw: controls (IRC CTCP \x01,
# colour \x03, C1), format/invisible characters, surrogates, private use,
# unassigned, and line/paragraph separators.
my %NO_RAW = map { $_ => 1 } qw(Cc Cf Cs Co Cn Zl Zp);
my $NO_RAW_RE = qr/[\p{Cc}\p{Cf}\p{Cs}\p{Co}\p{Cn}\p{Zl}\p{Zp}]/;

# The inputs a call actually gave. Text counts when it is non-empty, so a lone
# space character can be identified; codepoints and name need a non-space.
sub given_modes {
  my (%args) = @_;
  return grep {
    my $value = _arg_text($args{$_});
    defined $value && ($_ eq 'text' ? length $value : $value =~ /\S/);
  } qw(text codepoints name);
}

sub lookup {
  my (%args) = @_;
  my @given = given_modes(%args);
  return $USAGE unless @given == 1;
  my $mode  = $given[0];
  my $input = _arg_text($args{$mode});

  my @items;    # code points (numbers) or [label, problem] pairs
  my $total;
  if ($mode eq 'text') {
    $total = length $input;
    @items = map { ord } split //, substr($input, 0, $MAX_ITEMS);
  }
  elsif ($mode eq 'codepoints') {
    for my $item (grep { length } split /[\s,;]+/, $input) {
      if ($item =~ /\A(?:[Uu]\+|0[xX])([0-9A-Fa-f]+)\z/) {
        (my $hex = $1) =~ s/\A0+(?=.)//;
        # More than six significant digits is past U+10FFFF; hex() never sees it.
        push @items, length $hex > 6 ? [$item, $ABOVE_MAX] : _checked(hex $hex, $item);
      }
      else {
        push @items, [$item, 'is not a code point (use forms like U+169B or 0x169B)'];
      }
    }
  }
  else {
    (my $name = uc $input) =~ s/\A\s+|\s+\z//g;
    $name =~ s/\s+/ /g;
    my $label = '"' . _safe_label($input) . '"';
    return "$label is a code point, not a name; pass it as codepoints."
      if $name =~ /\A(?:U\+|0X)[0-9A-F]+\z/;
    # string_vianame also knows named sequences; only a single character counts.
    my $chars = eval { charnames::string_vianame($name) };
    return "No Unicode character is named $label." unless defined $chars && length $chars;
    return "$label names a sequence of " . length($chars) . ' characters, not a single character.'
      if length $chars > 1;
    @items = (ord $chars);
  }
  return $USAGE unless @items;

  $total //= @items;
  splice @items, $MAX_ITEMS if @items > $MAX_ITEMS;
  my @lines = map { ref $_ ? _safe_label($_->[0]) . " $_->[1]" : describe($_) } @items;
  my $extra = $total - @items;
  push @lines, "($extra more not shown; the limit is $MAX_ITEMS per call.)" if $extra > 0;
  return join "\n", @lines;
}

sub describe {
  my ($cp) = @_;
  my $id    = sprintf 'U+%04X', $cp;
  my $block = Unicode::UCD::charblock($cp) // 'No_Block';
  return "$id <surrogate> (block $block; not a character on its own)"
    if $cp >= 0xD800 && $cp <= 0xDFFF;
  my $info = Unicode::UCD::charinfo($cp);
  unless ($info) {
    my $nonchar = ($cp >= 0xFDD0 && $cp <= 0xFDEF) || ($cp & 0xFFFE) == 0xFFFE;
    return "$id " . ($nonchar ? '<noncharacter>' : '<unassigned>') . " (block $block)";
  }
  my $cat    = $info->{category} // 'Cn';
  my $script = Unicode::UCD::charscript($cp) // 'Unknown';
  my $name   = charnames::viacode($cp);
  $name = $cat eq 'Co' ? '<private use>' : '<unnamed>' unless defined $name && length $name;
  my $shown = '';
  unless ($NO_RAW{$cat}) {
    $shown = chr $cp;
    $shown = "\x{25CC}$shown" if $cat =~ /\AM/;    # a combining mark sits on a dotted circle
    $shown .= ' ';
  }
  return "$id $shown$name (script $script, block $block, category $cat)";
}

# One argument as plain text, or undef when it is missing. The tool's input
# schema only lets strings through; anything else counts as not given.
sub _arg_text {
  my ($value) = @_;
  return defined $value && !ref $value ? "$value" : undef;
}

sub _checked {
  my ($cp, $label) = @_;
  return $cp if $cp <= 0x10FFFF;
  return [$label, $ABOVE_MAX];
}

# Echo user-supplied labels without control or invisible characters.
sub _safe_label {
  my ($s) = @_;
  $s =~ s/$NO_RAW_RE/\x{FFFD}/g;
  return length $s > 80 ? substr($s, 0, 80) . '...' : $s;
}

1;
