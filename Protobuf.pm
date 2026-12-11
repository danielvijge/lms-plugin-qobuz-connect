package Plugins::QobuzConnect::Protobuf;

# Just enough of protobuf (proto3) for the Qobuz Connect messages. A message
# type is described by a hash of field number => [name, type, repeated].
# Types are the scalar protobuf types or the name of another message type.
#
# Numbers are handled without 64-bit integer operations, so this also runs on
# a Perl built with 32-bit integers (Raspberry Pi OS 32-bit and the like).

use strict;

my %WIRE_TYPE = (
	int32   => 0,
	uint32  => 0,
	uint64  => 0,
	bool    => 0,
	enum    => 0,
	fixed32 => 5,
	fixed64 => 1,
	string  => 2,
	bytes   => 2,
);

sub new {
	my ($class, $schema) = @_;
	return bless { schema => $schema }, $class;
}

sub encode {
	my ($self, $type, $message) = @_;

	my $fields = $self->{schema}->{$type} or die "unknown message type $type\n";
	my $out = '';

	for my $number (sort { $a <=> $b } keys %$fields) {
		my ($name, $fieldType, $repeated) = @{ $fields->{$number} };
		my $value = $message->{$name};
		next unless defined $value;

		my $wire = $WIRE_TYPE{$fieldType} // 2;
		my @values = $repeated ? @$value : ($value);

		# repeated numbers are packed
		if ($repeated && $wire != 2) {
			next unless @values;
			my $packed = join '', map { _encodeScalar($fieldType, $_) } @values;
			$out .= _varint($number * 8 + 2) . _varint(length $packed) . $packed;
			next;
		}

		for my $item (@values) {
			my $bytes = exists $WIRE_TYPE{$fieldType}
				? _encodeScalar($fieldType, $item)
				: $self->encode($fieldType, $item);

			$bytes = _varint(length $bytes) . $bytes if $wire == 2;
			$out .= _varint($number * 8 + $wire) . $bytes;
		}
	}

	return $out;
}

sub decode {
	my ($self, $type, $bytes) = @_;

	my $fields = $self->{schema}->{$type} or die "unknown message type $type\n";
	my $message = {};
	my $pos = 0;
	my $end = length $bytes;

	while ($pos < $end) {
		my ($key) = _readVarint(\$bytes, \$pos);
		my $number = int($key / 8);
		my $wire = $key % 8;

		my $raw;
		if ($wire == 0) {
			$raw = [ _readVarint(\$bytes, \$pos) ];
		}
		elsif ($wire == 1) {
			$raw = _take(\$bytes, \$pos, 8);
		}
		elsif ($wire == 2) {
			my ($length) = _readVarint(\$bytes, \$pos);
			$raw = _take(\$bytes, \$pos, $length);
		}
		elsif ($wire == 5) {
			$raw = _take(\$bytes, \$pos, 4);
		}
		else {
			die "unsupported wire type $wire\n";
		}

		my $field = $fields->{$number} or next;
		my ($name, $fieldType, $repeated) = @$field;
		my $fieldWire = $WIRE_TYPE{$fieldType} // 2;

		my @values;
		if ($wire == 2 && $fieldWire != 2) {
			# packed numbers
			my $p = 0;
			while ($p < length $raw) {
				if ($fieldWire == 0) {
					push @values, _scalarFromVarint($fieldType, [ _readVarint(\$raw, \$p) ]);
				}
				else {
					my $size = $fieldWire == 5 ? 4 : 8;
					push @values, _scalarFromFixed($fieldType, _take(\$raw, \$p, $size));
				}
			}
		}
		elsif ($wire == 0) {
			@values = (_scalarFromVarint($fieldType, $raw));
		}
		elsif ($wire == 1 || $wire == 5) {
			@values = (_scalarFromFixed($fieldType, $raw));
		}
		elsif (exists $WIRE_TYPE{$fieldType}) {
			@values = ($raw);
		}
		else {
			@values = ($self->decode($fieldType, $raw));
		}

		if ($repeated) {
			push @{ $message->{$name} }, @values;
		}
		else {
			$message->{$name} = $values[-1];
		}
	}

	return $message;
}

sub _encodeScalar {
	my ($type, $value) = @_;

	return pack('V', $value) if $type eq 'fixed32';
	return pack('VV', $value % 4294967296, int($value / 4294967296)) if $type eq 'fixed64';

	if ($type eq 'string') {
		utf8::encode($value) if utf8::is_utf8($value);
		return $value;
	}
	return $value if $type eq 'bytes';

	return _varint($value ? 1 : 0) if $type eq 'bool';
	return _negativeVarint($value) if $value < 0;
	return _varint($value);
}

sub _varint {
	my $value = shift;

	my $out = '';
	while ($value >= 128) {
		$out .= chr(($value % 128) | 128);
		$value = int($value / 128);
	}
	return $out . chr($value);
}

# A negative int32 is sent as the 64-bit two's complement: ten bytes.
sub _negativeVarint {
	my $value = shift;

	my $bits = ('1' x 32) . sprintf('%032b', 4294967296 + $value);
	my $out = '';
	for (my $end = 64; $end > 0; $end -= 7) {
		my $start = $end - 7 < 0 ? 0 : $end - 7;
		my $group = oct('0b' . substr($bits, $start, $end - $start));
		$out .= chr($group | ($start > 0 ? 128 : 0));
	}
	return $out;
}

# Returns the value, and its lowest 32 bits exactly (for int32).
sub _readVarint {
	my ($bytes, $pos) = @_;

	my ($value, $low, $shift) = (0, 0, 0);
	while (1) {
		die "truncated varint\n" if $$pos >= length $$bytes;
		my $byte = ord(substr($$bytes, $$pos++, 1));
		my $group = $byte & 127;
		$value += $group * 2 ** $shift;
		$low += $group * 2 ** $shift if $shift < 35;
		last unless $byte & 128;
		$shift += 7;
	}

	return ($value, $low - 4294967296 * int($low / 4294967296));
}

sub _scalarFromVarint {
	my ($type, $raw) = @_;
	my ($value, $low) = @$raw;

	return $value ? 1 : 0 if $type eq 'bool';
	return $low >= 2147483648 ? $low - 4294967296 : $low if $type eq 'int32';
	return $value;
}

sub _scalarFromFixed {
	my ($type, $raw) = @_;

	if (length $raw == 8) {
		my ($low, $high) = unpack('VV', $raw);
		return $high * 4294967296 + $low;
	}
	return unpack('V', $raw);
}

sub _take {
	my ($bytes, $pos, $length) = @_;
	die "truncated message\n" if $$pos + $length > length $$bytes;
	my $out = substr($$bytes, $$pos, $length);
	$$pos += $length;
	return $out;
}

1;
