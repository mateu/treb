package Bot::IRCIdentity;
use strict;
use warnings;
use Exporter 'import';
our @EXPORT_OK = qw(irc_fold irc_scope irc_allowlist irc_allowed);

sub irc_fold {
  my ($value, $mapping) = @_;
  $value //= '';
  $mapping //= $ENV{IRC_CASEMAPPING} // 'rfc1459';
  die "Unsupported IRC casemapping\n" unless $mapping =~ /\A(?:ascii|strict-rfc1459|rfc1459)\z/;
  $value =~ tr/A-Z/a-z/;
  $value =~ tr/[]\\/{}|/ unless $mapping eq 'ascii';
  $value =~ tr/^/~/ if $mapping eq 'rfc1459';
  return $value;
}

sub irc_scope {
  my (%args) = @_;
  my $network = lc($args{network} // $ENV{IRC_SERVER} // 'irc.perl.org');
  my $channel = $args{channel} // '';
  die "Network and public channel required\n"
    unless length($network) && length($network) <= 255 && $network !~ /[\s\x00]/
      && $channel =~ /\A[#&][^\s,\x00]{1,199}\z/;
  return ($network, irc_fold($channel));
}

# A comma-separated allowlist of people who may do privileged things from IRC.
# An entry is `nick` or `nick!user@host`; the user@host part may use * and ?.
# A nick is whatever a client claims, while the server vouches for the host in
# a message prefix, so only an entry with a mask authenticates the speaker. A
# bare nick accepts any user and host. A malformed entry is an error, so a typo
# cannot quietly widen or empty the list.
sub irc_allowlist {
  my ($text, $mapping) = @_;
  my @entries;
  for my $item (split /,/, $text // '') {
    $item =~ s/\A\s+|\s+\z//g;
    next unless length $item;
    my ($nick, $mask) = split /!/, $item, 2;
    die "Allowlist entries must be nick or nick!user\@host\n"
      unless $nick =~ /\A[A-Za-z0-9\[\]\\`_^{|}-]{1,64}\z/
        && (!defined($mask) || $mask =~ /\A[^!\@\s,]+\@[^!\@\s,]+\z/);
    push @entries, { nick => irc_fold($nick, $mapping), mask => defined $mask ? lc $mask : undef };
  }
  return \@entries;
}

sub _mask_matches {
  my ($mask, $userhost) = @_;
  my $pattern = join '', map { $_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta } split //, $mask;
  return $userhost =~ /\A$pattern\z/s ? 1 : 0;
}

# True when one entry names this nick and, if it has a mask, the speaker's
# user@host (the part of the IRC prefix after `!`) matches it.
sub irc_allowed {
  my ($entries, $nick, $userhost, $mapping) = @_;
  return 0 unless defined $nick && length $nick;
  my $key = irc_fold($nick, $mapping);
  for my $entry (@{ $entries || [] }) {
    next unless $entry->{nick} eq $key;
    return 1 unless defined $entry->{mask};
    return 1 if defined $userhost && length $userhost && _mask_matches($entry->{mask}, lc $userhost);
  }
  return 0;
}
1;
