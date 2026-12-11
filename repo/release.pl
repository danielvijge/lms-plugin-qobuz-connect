#!/usr/bin/perl
# Points repo.xml at a release: sets the version, the zip's url and its
# SHA-1, which LMS checks before installing.
#
#   perl repo/release.pl repo/repo.xml <version> <zip> <release download url>

use strict;
use Digest::SHA;
use File::Basename qw(basename);

my ($repoFile, $version, $zipFile, $url) = @ARGV;
die "usage: $0 repo.xml version zip url\n" unless $url;

my $sha = Digest::SHA->new(1)->addfile($zipFile, 'b')->hexdigest;
my $zipUrl = "$url/" . basename($zipFile);

open my $in, '<', $repoFile or die "$repoFile: $!\n";
my $xml = do { local $/; <$in> };
close $in;

$xml =~ s{(<plugin [^>]*\bversion=")[^"]*(")}{$1$version$2} or die "no plugin version in $repoFile\n";
$xml =~ s{<url>[^<]*</url>}{<url>$zipUrl</url>} or die "no url in $repoFile\n";
$xml =~ s{<sha>[^<]*</sha>}{<sha>$sha</sha>} or die "no sha in $repoFile\n";

open my $out, '>', $repoFile or die "$repoFile: $!\n";
print $out $xml;
close $out;

print "version $version, sha $sha\n";
