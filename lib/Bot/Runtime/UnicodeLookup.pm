package Bot::Runtime::UnicodeLookup;
# ABSTRACT: Exact Unicode facts for the unicode_lookup tool
use strict;
use warnings;
use charnames ();
use Unicode::UCD ();
use Bot::Runtime::UnicodeLookup::Additions ();

# Facts come from the Perl core Unicode tables, never from the model's memory.
# Characters added to Unicode after those tables come from the generated
# Additions table (script/update-unicode-additions), consulted only when Perl
# doesn't know a code point or a name.
our $MAX_ITEMS = 64;

# The Unicode version of Perl's own tables; tests may localize it.
our $PERL_UNICODE = Unicode::UCD::UnicodeVersion();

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
    unless (defined $chars && length $chars) {
      my $cp = _added_code_point_named($name);
      return "No character is named $label as of Unicode " . as_of_version() . '.' unless defined $cp;
      $chars = chr $cp;
    }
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
  my $block = _block($cp);
  return "$id <surrogate> (block $block; not a character on its own)"
    if $cp >= 0xD800 && $cp <= 0xDFFF;
  my ($cat, $script, $name);
  if (my $info = Unicode::UCD::charinfo($cp)) {
    $cat    = $info->{category} // 'Cn';
    $script = Unicode::UCD::charscript($cp) // 'Unknown';
    $name   = charnames::viacode($cp);
  }
  elsif (my $added = _added_char($cp)) {
    ($cat, $script, $name) = @{$added}{qw(category script name)};
  }
  else {
    my $nonchar = ($cp >= 0xFDD0 && $cp <= 0xFDEF) || ($cp & 0xFFFE) == 0xFFFE;
    return "$id <noncharacter> (block $block)" if $nonchar;
    return "$id <unassigned as of Unicode " . as_of_version() . "> (block $block)";
  }
  $name = $cat eq 'Co' ? '<private use>' : '<unnamed>' unless defined $name && length $name;
  my $shown = '';
  unless ($NO_RAW{$cat}) {
    $shown = chr $cp;
    $shown = "\x{25CC}$shown" if $cat =~ /\AM/;    # a combining mark sits on a dotted circle
    $shown .= ' ';
  }
  return "$id $shown$name (script $script, block $block, category $cat)";
}

# The newest Unicode version a miss was checked against: the newer of Perl's
# tables and the Additions table, unless Perl's tables are older than the
# Additions baseline, which leaves a gap the table doesn't cover.
sub as_of_version {
  my $table = $Bot::Runtime::UnicodeLookup::Additions::UNICODE_VERSION;
  my $base  = $Bot::Runtime::UnicodeLookup::Additions::BASELINE;
  my $v = _version_cmp($PERL_UNICODE, $base) < 0 ? $PERL_UNICODE
    : _version_cmp($PERL_UNICODE, $table) > 0   ? $PERL_UNICODE
    :                                             $table;
  return join '.', (split /\./, $v)[0, 1];
}

sub _version_cmp {
  my @a = split /\./, $_[0];
  my @b = split /\./, $_[1];
  for my $i (0 .. 2) {
    my $c = ($a[$i] // 0) <=> ($b[$i] // 0);
    return $c if $c;
  }
  return 0;
}

sub _block {
  my ($cp) = @_;
  my $block = Unicode::UCD::charblock($cp);
  return $block if defined $block && $block ne 'No_Block';
  for my $b (@{ _additions()->{blocks} }) {
    return $b->[2] if $cp >= $b->[0] && $cp <= $b->[1];
  }
  return 'No_Block';
}

# A character from the Additions table as {category, script, name}, or undef.
sub _added_char {
  my ($cp) = @_;
  my $table = _additions();
  return $table->{chars}{$cp} if $table->{chars}{$cp};
  for my $run (@{ $table->{runs} }) {
    next unless $cp >= $run->{first} && $cp <= $run->{last};
    return { %$run, name => $run->{prefix} . sprintf('%04X', $cp) };
  }
  return;
}

# The code point an upper-cased, space-collapsed name gives in the Additions
# table: an exact name, or a pattern name (prefix plus canonical hex, as Perl
# requires) inside a run with that prefix.
sub _added_code_point_named {
  my ($name) = @_;
  my $table = _additions();
  return $table->{names}{$name} if exists $table->{names}{$name};
  my ($prefix, $hex) = $name =~ /\A(.+-)([0-9A-F]{4,6})\z/ or return;
  my $cp = hex $hex;
  return unless sprintf('%04X', $cp) eq $hex;
  for my $run (@{ $table->{runs} }) {
    return $cp if $run->{prefix} eq $prefix && $cp >= $run->{first} && $cp <= $run->{last};
  }
  return;
}

# The parsed Additions table, built on first use.
my $ADDITIONS;

sub _additions {
  return $ADDITIONS if $ADDITIONS;
  my (%chars, %names, @runs, @blocks);
  for my $line (Bot::Runtime::UnicodeLookup::Additions::lines()) {
    my ($type, @f) = split /\t/, $line;
    if ($type eq 'c') {
      my $cp = hex $f[0];
      $chars{$cp} = { category => $f[1], script => $f[2], age => $f[3], name => $f[4] };
      $names{ $f[4] } = $cp;
    }
    elsif ($type eq 'r') {
      push @runs, { first => hex $f[0], last => hex $f[1], category => $f[2], script => $f[3], age => $f[4], prefix => $f[5] };
    }
    elsif ($type eq 'b') {
      push @blocks, [ hex $f[0], hex $f[1], $f[2] ];
    }
  }
  return $ADDITIONS = { chars => \%chars, names => \%names, runs => \@runs, blocks => \@blocks };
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
