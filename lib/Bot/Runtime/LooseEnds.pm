package Bot::Runtime::LooseEnds;

use strict;
use warnings;
use Burt::Dream::LooseEnds;
use Bot::Runtime::ConversationMemory qw(scoped_channel);

sub is_command {
  my ($me, $msg) = @_;
  return $msg =~ /\A\s*\Q$me\E[:,]\s*loose\s+ends\s*\??\s*\z/i;
}

sub _digest {
  my ($self, $channel) = @_;
  my $me = $self->get_nickname;
  my $dream = Burt::Dream::LooseEnds->new(me => $me, max_lines => 3);
  my $rows = $self->memory->recent_public_messages(
    channel => scoped_channel($self, $channel), limit => 200);
  for my $row (@$rows) {
    next if $row->{direction} eq 'in' && !$self->_is_human_nick($row->{nick});
    # The journal includes the command itself. It isn't a follow-up.
    next if is_command($me, $row->{message});
    $dream->ingest_row($row);
  }
  my $digest = $dream->sweep(now => time());
  return [map {
    my $source = $_->{evidence}[-1];
    my $excerpt = $_->{text};
    substr($excerpt, 67) = '...' if length($excerpt) > 70;
    sprintf 'Loose ends: possibly unanswered (#%d, %s) %s asked: "%s"',
      $source->{n}, $source->{ts}, $_->{nick}, $excerpt
  } @{$digest->{nudges}}];
}

sub reply {
  my ($self, $channel) = @_;
  my $lines = eval { _digest($self, $channel) };
  if (!$lines) {
    $self->info('Loose ends journal scan failed');
    $lines = ['Loose ends: I could not check the channel journal.'];
  } elsif (!@$lines) {
    $lines = ['Loose ends: no likely unanswered questions for me aged 1h+ in the last 200 lines.'];
  }
  # One send lets the IRC queue pace the lines in ranking order.
  $self->_send_to_channel($channel, join "\n", @$lines);
  return 1;
}

1;
