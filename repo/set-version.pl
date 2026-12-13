#!/usr/bin/perl
# Copies install.xml from stdin to stdout with the plugin's version set.
#
#   perl repo/set-version.pl <version> < install.xml

use strict;

my ($version) = @ARGV;
die "usage: $0 version < install.xml\n" unless defined $version;

my $xml = do { local $/; <STDIN> };
$xml =~ s{<version>[^<]*</version>}{<version>$version</version>} or die "no version in install.xml\n";
print $xml;
