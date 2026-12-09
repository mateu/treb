package Bot::IRCText;
# ABSTRACT: Decode text that arrives from IRC as octets
use strict;
use warnings;
use Exporter 'import';
use IRC::Utils ();

our @EXPORT_OK = qw(decode_irc_text);

# POE::Component::IRC hands event handlers raw octets, and IRC declares no
# encoding. Decode once, at the event boundary: UTF-8 when the octets are valid
# UTF-8, otherwise CP1252 for older clients. Without this, each byte of a
# multibyte character becomes its own Latin-1 character and is UTF-8 encoded a
# second time on the way to logs, memory and the model ("caf" + U+00E9 arrives
# as "caf" + U+00C3 U+00A9; an Ogham letter as U+00E1 plus two invisible C1 controls).
sub decode_irc_text {
  my ($text) = @_;
  return $text unless defined $text && length $text;
  return $text unless $text =~ /[^\x00-\x7f]/;    # ASCII reads the same either way
  return $text if $text =~ /[^\x00-\xff]/;         # already characters: never decode twice
  return IRC::Utils::decode_irc($text);
}

1;
