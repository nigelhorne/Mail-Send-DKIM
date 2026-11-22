#!/usr/bin/env perl
#
# The rollup answers a question the per-IP rows cannot: how much of the corpus
# is one network, so that a decision to block a provider can rest on a number
# rather than on a tally of the rows above.  It is computed from the whois owner
# the rows already show, so the test puts a whois of its own on PATH and gives
# each address a fixed answer; nothing here reaches the network.

use strict;
use warnings;

use Test::Most;

use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use File::Temp qw(tempdir);

# The stub is a shell script, and so is the timeout that runs it.
plan skip_all => 'whois is stubbed with shell scripts on PATH' if($^O eq 'MSWin32');

my $SCRIPT = File::Spec->catfile(dirname(File::Spec->rel2abs($0)), File::Spec->updir(), 'bin', 'dmarc-summary');
plan skip_all => "Cannot find $SCRIPT" unless(-r $SCRIPT);

my $TMP = tempdir(CLEANUP => 1);
my $STUBS = File::Spec->catdir($TMP, 'bin');

sub slurp
{
	my $path = shift;

	local $/;
	open(my $fh, '<', $path) or return '';
	my $text = <$fh>;
	close($fh);

	return $text;
}

sub spew
{
	my ($path, $text, $mode) = @_;

	open(my $fh, '>', $path) or die "Cannot write $path: $!";
	print {$fh} $text;
	close($fh);

	chmod($mode, $path) if(defined($mode));

	return;
}

# A report with the records given, named and counted as the reporters count
# them.  Every record is unsigned, because that is what the forgeries in this
# corpus look like and it keeps the NOTE column out of the way of the rollup.
sub report_xml
{
	my (@records) = @_;

	my $body = join('', map {
		my $ip = $_->{'ip'};
		my $count = $_->{'count'} // 1;
		<<"RECORD";
  <record>
    <row>
      <source_ip>$ip</source_ip>
      <count>$count</count>
      <policy_evaluated>
        <disposition>quarantine</disposition>
        <dkim>fail</dkim>
        <spf>fail</spf>
      </policy_evaluated>
    </row>
    <identifiers>
      <header_from>bandsman.co.uk</header_from>
    </identifiers>
    <auth_results>
      <spf>
        <domain>bandsman.co.uk</domain>
        <result>softfail</result>
      </spf>
    </auth_results>
  </record>
RECORD
	} @records);

	return <<"REPORT";
<?xml version="1.0" encoding="UTF-8" ?>
<feedback>
  <version>1.0</version>
  <report_metadata>
    <org_name>google.com</org_name>
    <email>noreply-dmarc-support\@google.com</email>
    <report_id>1234567890</report_id>
    <date_range>
      <begin>1795132800</begin>
      <end>1795219199</end>
    </date_range>
  </report_metadata>
  <policy_published>
    <domain>bandsman.co.uk</domain>
    <adkim>r</adkim>
    <aspf>r</aspf>
    <p>quarantine</p>
    <sp>quarantine</sp>
    <pct>100</pct>
  </policy_published>
$body</feedback>
REPORT
}

# The whois the programme will find, answering from the registry fields the
# lookup reads.  One owner is deliberately longer than any column in the output,
# so that a name cut down to fit is caught rather than silently added to another
# owner with the same prefix.  Two of the addresses are the same provider as the
# registries actually spell it: one range answers with an OrgName and the other
# with only a NetName.
sub stub_whois
{
	make_path($STUBS);

	spew(File::Spec->catfile($STUBS, 'whois'), <<'WHOIS', oct(755));
#!/bin/sh
case "$1" in
	192.0.2.1)
		echo 'OrgName:   DigitalOcean, LLC'
		;;
	192.0.2.2)
		echo 'NetName:   DIGITALOCEAN'
		;;
	192.0.2.3)
		echo 'org-name:  "Cloud Technologies" LLC trading as Cloud.ru'
		echo 'country:   RU'
		;;
	*)
		echo 'NetName:   NOTHING-1'
		;;
esac
WHOIS

	# The lookup is wrapped in timeout, which macOS does not install, so the
	# stub stands in for it and the programme still runs whatever is on PATH.
	spew(File::Spec->catfile($STUBS, 'timeout'), <<'TIMEOUT', oct(755));
#!/bin/sh
shift
exec "$@"
TIMEOUT

	return;
}

# Run the programme as a programme: the rollup is written to standard output
# and nowhere else, so it has to be read from a real one.
sub run_script
{
	my (@args) = @_;

	my $out = File::Spec->catfile($TMP, 'stdout.txt');
	my $err = File::Spec->catfile($TMP, 'stderr.txt');

	local $ENV{'PATH'} = join(':', $STUBS, $ENV{'PATH'} // '');

	my $pid = fork();
	die "fork: $!" unless(defined($pid));

	if(!$pid) {
		open(STDOUT, '>', $out) or exit 127;
		open(STDERR, '>', $err) or exit 127;
		exec($^X, $SCRIPT, @args) or exit 127;
	}

	waitpid($pid, 0);

	return ($? >> 8, slurp($out), slurp($err));
}

stub_whois();

# Two reports, ten messages between them, eight of them from two addresses of
# one network: the rollup has to add the addresses together, which is the whole
# point of it.
my $first = File::Spec->catfile($TMP, 'first.xml');
my $second = File::Spec->catfile($TMP, 'second.xml');

spew($first, report_xml({'ip' => '192.0.2.1', 'count' => 5}));
spew($second, report_xml({'ip' => '192.0.2.2', 'count' => 3}, {'ip' => '192.0.2.3', 'count' => 2}));

subtest 'the rollup totals the corpus by owner' => sub {
	my ($status, $out, $err) = run_script($first, $second);

	is($status, 0, 'it exits 0') or diag($err);
	like($out, qr/\bTOTAL: 2 files, 10 messages\b/, 'the grand total is unchanged');

	like($out, qr/^\tOWNER\s+MESSAGES\s+SHARE$/m, 'the rollup is headed by owner, messages and share');

	like($out, qr/^\tDigitalOcean, LLC\s+8\s+80\.0%$/m,
		'both addresses of one owner are one line, with the share of the corpus');

	like($out, qr/^\t"Cloud Technologies" LLC trading as Cloud\.ru\s+2\s+20\.0%$/m,
		'a long owner name is not cut down to the column width');
};

subtest 'one provider is one line however the registry spells it' => sub {
	my ($status, $out, $err) = run_script($first, $second);

	is($status, 0, 'it exits 0') or diag($err);

	my @lines = $out =~ /^\t(DigitalOcean, LLC|DIGITALOCEAN)\s+\d+\s+\d+\.\d%$/mg;
	is_deeply(\@lines, ['DigitalOcean, LLC'],
		'the OrgName and the NetName spelling are one line, under the fuller name')
		or diag($out);

	like($out, qr/^\tDigitalOcean, LLC\s+8\s+80\.0%$/m,
		'and the messages of both addresses are in it');
};

subtest 'the biggest owner comes first' => sub {
	my ($status, $out, $err) = run_script($first, $second);

	is($status, 0, 'it exits 0') or diag($err);

	my ($do) = $out =~ /^\t(DigitalOcean, LLC)\s/m;

	is($do, 'DigitalOcean, LLC', 'the busiest owner is in the rollup');
	ok(index($out, 'DigitalOcean, LLC') < index($out, '"Cloud Technologies" LLC'),
		'and it is listed above the smaller one');
};

subtest 'one report is summarised without a rollup' => sub {
	my ($status, $out, $err) = run_script($first);

	is($status, 0, 'it exits 0') or diag($err);
	unlike($out, qr/\bSHARE\b/, 'there is nothing to total by owner against');
	unlike($out, qr/\bTOTAL:/, 'and no grand total either');
	like($out, qr/192\.0\.2\.1\s+5/, 'the per-IP row is still there') or diag($out);
};

subtest 'the rollup uses the names the rows show' => sub {
	my ($status, $out, $err) = run_script($first, $second);

	is($status, 0, 'it exits 0') or diag($err);

	my %owners = map { $_ => 1 } $out =~ /^\t(\S.*?)\s{2,}\d+\s+\d+\.\d%$/mg;
	ok($owners{'DigitalOcean, LLC'}, 'the owner is named as whois gives it')
		or diag($out);
};

done_testing();
