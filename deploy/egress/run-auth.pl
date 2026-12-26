#!/usr/bin/perl
# squid basic-auth helper for the per-run egress credential (docs/egress-policy.md "Attribution").
# One "user password" line per request on stdin, URL-escaped; answers "OK egress_run=<user>" or ERR.
# The user is r1.<session>.<run seq>.<expiry>, the password is
# HMAC-SHA256(CLOUD_AGENTS_EGRESS_AUTH_SECRET, "cloudagents-egress:v1:<user>") in lowercase hex,
# the same as CloudAgents.EgressAuth.password. Nothing is ever printed but OK and ERR.
use strict;
use warnings;
use Digest::SHA qw(hmac_sha256_hex);

$| = 1;
my $secret = $ENV{CLOUD_AGENTS_EGRESS_AUTH_SECRET} // '';

sub valid {
    my ($user, $pass) = @_;
    return 0 unless length($secret) >= 32 && defined $user && defined $pass;
    return 0 unless $user =~ /\Ar1\.[A-Za-z0-9_-]{1,64}\.(?:-1|[0-9]{1,9})\.([0-9]{10,12})\z/;
    return 0 unless $1 > time();
    my $want = hmac_sha256_hex("cloudagents-egress:v1:$user", $secret);
    return 0 unless length($pass) == length($want);
    my $diff = 0;
    $diff |= ord(substr($pass, $_, 1)) ^ ord(substr($want, $_, 1)) for 0 .. length($want) - 1;
    return $diff == 0 && !revoked($user);
}

# Credentials of runs that have ended, one per line, written by the log collector
# (docs/egress-policy.md "Revocation"). No file: nothing revoked. A file that cannot be read
# refuses everyone.
sub revoked {
    my ($user) = @_;
    my $path = $ENV{EGRESS_REVOKED_LIST} // '/var/lib/egress-revoked/revoked';
    return 0 unless -e $path;
    open(my $list, '<', $path) or return 1;
    while (my $line = <$list>) {
        chomp $line;
        return 1 if $line eq $user;
    }
    return 0;
}

while (my $line = <STDIN>) {
    chomp $line;
    my ($user, $pass) = split / /, $line, 2;
    s/%([0-9A-Fa-f]{2})/chr hex $1/ge for grep { defined } $user, $pass;
    # The note is what the log calls the run: set only here, for a credential that verified.
    print valid($user, $pass) ? "OK egress_run=$user\n" : "ERR\n";
}
