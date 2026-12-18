#########################################################################
# OpenKore - ThanatosRO protocol profile (experimental v11)
# Confirmed from official-client captures:
#   map_login          0944 (19 bytes)
#   sync               0866 (6 bytes)
#   character_move     0361 (5 bytes, inherited)
#   actor_action       083C (7 bytes)
#     target 00000000, type 2 = sit
#     target 00000000, type 3 = stand
#     target actor ID, type 7 = continuous attack
#   actor_info_request 0936 (6 bytes)
#   skill_use         091B (10 bytes: level + skillID + targetID)
#   storage_item_add  0879 (8 bytes: index + amount)
#   storage_item_remove 023B (8 bytes: index + amount)
#########################################################################
package Network::Send::kRO::RagexeRE_ThanatosRO_2026_08_04;

use strict;
use warnings;
use base qw(Network::Send::kRO::RagexeRE_2017_06_14b);
use Utils qw(getTickCount);
use Plugins;
use Log qw(message warning error debug);

sub new {
	my ($class) = @_;
	my $self = $class->SUPER::new(@_);
	
	
	# ThanatosRO - Compra de itens em NPC
    # Quantidade: 2 bytes
    # ID do item: 4 bytes
    $self->{send_buy_bulk_pack} = 'v V';

	my %packets = (
		'007D' => ['map_loaded'],
		'014D' => ['guild_check'],
		'014F' => ['guild_info_request', 'V', [qw(type)]],
		'021D' => ['less_effect', 'V', [qw(flag)]],
		'0447' => ['blocking_play_cancel'],
		#'083C' => ['actor_action', 'a4 C', [qw(targetID type)]],
		'0437' => ['actor_action', 'a4 C', [qw(targetID type)]],
		'035F' => ['character_move', 'a3', [qw(coords)]],
		#'0866' => ['sync', 'V', [qw(time)]],
		'0360' => ['sync', 'V', [qw(time)]],
		'0361' => ['actor_look_at', 'v C', [qw(head body)]],
		'08C9' => ['request_cashitems'],
		'0936' => ['actor_info_request', 'a4', [qw(ID)]],
		#'0944' => ['map_login', 'a4 a4 a4 V C', [qw(accountID charID sessionID tick sex)]],
		'0436' => ['map_login', 'a4 a4 a4 V V C', [qw(accountID charID sessionID unknown tick sex)]],
	);
	$self->{packet_list}{$_} = $packets{$_} for keys %packets;

	my %handlers = qw(
		map_loaded 007D
		guild_check 014D
		guild_info_request 014F
		less_effect 021D
		character_move      035F
		actor_look_at       0361
		blocking_play_cancel 0447
		actor_action 0437
		sync 0360
		request_cashitems 08C9
		actor_info_request 0936
		map_login 0436
	);
	$self->{packet_lut}{$_} = $handlers{$_} for keys %handlers;

	$self->{oro_map_loaded_count} = 0;
	$self->{oro_bootstrap_sent} = 0;

	return $self;
}

sub _oro_send_raw {
	my ($self, $label, $msg) = @_;
	#message "ThanatosRO SEND $label len=" . length($msg) . " hex=" . unpack('H*', $msg) . "\n", 'sendPacket';
	
	$self->sendToServer($msg);
}

# Do not use reconstruct() here: the external packet-length table in this
# installation can truncate shuffled packets to two bytes.
sub sendMapLogin {
	my ($self, $accountID, $charID, $sessionID, $sex) = @_;
	$sex = 0 if !defined($sex) || $sex < 0 || $sex > 1;

	my $msg = pack(
		'v a4 a4 a4 V V C',
		#0x0944,
		0x0436,
		$accountID,
		$charID,
		$sessionID,
		0,
		getTickCount(),
		$sex
	);

	die "Invalid ThanatosRO map_login size: " . length($msg)
		#unless length($msg) == 19;
		unless length($msg) == 23;

	$self->_oro_send_raw('0436 map_login', $msg);
}

# The official client sends 021D immediately before each 007D.
# On the second map-loaded notification it also sends a second 0866.
sub sendMapLoaded {
	my ($self) = @_;
	$self->{oro_map_loaded_count}++;

	$self->_oro_send_raw('021D less_effect(0)', pack('vV', 0x021D, 0));
	$self->_oro_send_raw('007D map_loaded', pack('v', 0x007D));
	
	
	#message "[ThanatosRO] Disparando packet/sendMapLoaded apos 007D\n";

	# 3. Avisa os plugins que o 007D acabou de ser enviado.
	Plugins::callHook('packet/sendMapLoaded', {sender => $self, count  => $self->{oro_map_loaded_count},} );
	
	#message "[ThanatosRO] packet/sendMapLoaded terminou\n";


	if ($self->{oro_map_loaded_count} >= 2) {
		$self->sendSync(1);
	}
}

sub sendSync {
	my ($self, $initialSync) = @_;
	
	#my $msg = pack('vV', 0x0866, getTickCount());
	my $msg = pack('vV', 0x0360, getTickCount());
	
	die "Invalid ThanatosRO sync size: " . length($msg)
		unless length($msg) == 6;
	
	#$self->_oro_send_raw('0866 sync', pack('vV', 0x0866, getTickCount()));
	
	#message "[ThanatosRO] 0360 sync raw=" . unpack('H*', $msg) . "\n";
	
	$self->sendToServer($msg);
}

# Official bootstrap sequence: 08C9, 014D, 014F(0), 014F(4),
# 014F(0), 014F(1).
sub sendGuildRequestInfo {
	my ($self, $page) = @_;

	if (!$self->{oro_bootstrap_sent}) {
		$self->{oro_bootstrap_sent} = 1;
		$self->_oro_send_raw('08C9 request_cashitems', pack('v', 0x08C9));
		$self->_oro_send_raw('014D guild_check', pack('v', 0x014D));
		for my $type (0, 4, 0, 1) {
			$self->_oro_send_raw("014F guild_info_request($type)", pack('vV', 0x014F, $type));
		}
		return;
	}

	$self->_oro_send_raw("014F guild_info_request($page)", pack('vV', 0x014F, $page));
}

# Suppress inherited automatic calls. The Receive profile sends one 0447
# only after the second server sync, matching the official capture.
sub sendBlockingPlayerCancel {
	return;
}

sub sendOROBlockingPlayerCancel {
	my ($self) = @_;
	$self->_oro_send_raw('0447 blocking_play_cancel', pack('v', 0x0447));
}

# Confirmed in oro_cliente_atacou.pcapng:
#   0936 + 4-byte actor ID
# Server responds with 0A30 containing the actor name/details.
#sub sendGetPlayerInfo {
#	my ($self, $ID) = @_;
#
#	unless (defined($ID) && length($ID) == 4) {
#		my $len = defined($ID) ? length($ID) : -1;
#		warning "ThanatosRO SUPPRESSED actor_info_request: invalid ID length=$len\n";
#		return;
#	}
#
#	my $msg = pack('v a4', 0x0936, $ID);
#	die "Invalid ThanatosRO actor_info_request size: " . length($msg)
#		unless length($msg) == 6;
#
#	#$self->_oro_send_raw('0936 actor_info_request ID=' . unpack('H*', $ID), $msg);
#	
#	message("[ThanatosRO] 083C raw=" . unpack('H*', $msg) . "\n");
#	
#	$self->sendToServer($msg);
#}

sub sendGetPlayerInfo {
	my ($self, $ID) = @_;

	my $hex = defined($ID)
		? unpack('H*', $ID)
		: '<undef>';

	#message "[ThanatosRO] SUPPRESSED 0936 actor_info_request ID=$hex\n";

	return;
}



# 087D is inherited from 2017-06-14b, but it was not observed in the
# supplied official-client captures. Keep it suppressed until confirmed.
sub sendGetCharacterName {
	#my ($self, $ID) = @_;
	#my $hex = defined($ID) ? unpack('H*', $ID) : '<undefined>';
	#message "ThanatosRO SUPPRESSED actor_name_request for ID=$hex\n", 'sendPacket';
	return;
}

# Confirmed actor_action layout:
#   083C 00000000 02 = sit
#   083C 00000000 03 = stand
#   083C <actorID> 07 = continuous attack
sub sendAction {
	my ($self, $targetID, $type) = @_;

	$type = -1 unless defined $type;
	my $defined = defined($targetID) ? 1 : 0;
	my $length = $defined ? length($targetID) : -1;
	my $hex = ($defined && $length > 0) ? unpack('H*', $targetID) : '<none>';

	#message "ThanatosRO sendAction type=$type target_defined=$defined target_len=$length target_hex=$hex\n", 'sendPacket';

	my %args = (
		monID => $targetID,
		flag  => $type,
	);

	Plugins::callHook('packet_pre/sendAttack', \%args)
		if $type == 0 || $type == 7;
	Plugins::callHook('packet_pre/sendSit', \%args)
		if $type == 2 || $type == 3;

	if ($args{return}) {
		$self->sendToServer($args{msg}) if defined $args{msg};
		return;
	}

	$targetID = $args{monID};
	$type = $args{flag};

	# OpenKore calls sendAction('0', 2/3) for sit/stand. The textual "0"
	# is not the wire ID. The official client sends four binary zero bytes.
	if ($type == 2 || $type == 3) {
		my $msg = pack('v V C', 0x083C, 0, $type);
		die "Invalid ThanatosRO sit/stand actor_action size: " . length($msg)
			unless length($msg) == 7;

		#$self->_oro_send_raw("083C actor_action target=00000000 type=$type", $msg);
		
		#message("[ThanatosRO] 083C raw=" . unpack('H*', $msg) . "\n");
		
		$self->sendToServer($msg);
		return;
	}

	unless ($type == 0 || $type == 7) {
		warning "ThanatosRO SUPPRESSED actor_action unknown type=$type\n";
		return;
	}

	unless (defined($targetID) && length($targetID) == 4) {
		my $bad_len = defined($targetID) ? length($targetID) : -1;
		warning "ThanatosRO SUPPRESSED actor_action attack: invalid target len=$bad_len\n";
		return;
	}
	
	my $msg = pack(
    'v a4 C',
    0x0437,
    $targetID,
    $type
	);

	die "Invalid ThanatosRO actor_action size: " . length($msg)
		unless length($msg) == 7;

	#message("[ThanatosRO] SEND 0437 actor_action target=" . unpack('H*', $targetID) . " type=$type raw=" . unpack('H*', $msg) . );

	$self->sendToServer($msg);

	return;
	
	
	

	#my $msg = pack('v a4 C', 0x083C, $targetID, $type);
	#die "Invalid ThanatosRO actor_action size: " . length($msg)
	#	unless length($msg) == 7;
	
	#message("[ThanatosRO] 083C raw=" . unpack('H*', $msg) . "\n");
	
	#$self->sendToServer($msg);
	
	
	# TESTE TEMPORARIO:
	# tipo 0/7 = tentativa de ataque normal.
	# Nao enviar ate confirmarmos se 083C realmente e o opcode correto
	# para ataque normal neste cliente ThanatosRO.
	#if ($type == 0 || $type == 7) {
	#	message(
	#		"[ThanatosRO] TESTE ataque normal SUPRIMIDO target=" .
	#		unpack('H*', $targetID) .
	#		" type=$type\n"
	#	);
	#
	#	return;
	#}
	
	
}


# Confirmed in oro_cliente_map.pcapng:
#   0361 + 3-byte packed coordinate string (5 bytes total)
# Do not use reconstruct() because the external packet-length table in this
# installation truncates shuffled packets to the two-byte opcode.
#sub sendMove {
#	my ($self, $x, $y) = @_;
#
#	my %args = (
#		x => $x,
#		y => $y,
#	);
#
#	# Reuse OpenKore's standard coordinate encoder without using reconstruct().
#	$self->reconstruct_character_move(\%args);
#	my $coords = $args{coords};
#
#	unless (defined($coords) && length($coords) == 3) {
#		my $len = defined($coords) ? length($coords) : -1;
#		warning "ThanatosRO SUPPRESSED character_move: invalid coord length=$len x=$x y=$y\n";
##		return;
#	}
#
#	my $msg = pack('v a3', 0x0361, $coords);
#	die "Invalid ThanatosRO character_move size: " . length($msg)
#		unless length($msg) == 5;
#
#	#$self->_oro_send_raw("0361 character_move x=$x y=$y coords=" . unpack('H*', $coords), $msg);
#	
#	message("[ThanatosRO] 083C raw=" . unpack('H*', $msg) . "\n");
#	
#	$self->sendToServer($msg);
#}





# ThanatosRO atual:
#   035F + 3-byte packed coordinates = character_move
sub sendMove {
	my ($self, $x, $y) = @_;

	my %args = (
		x => $x,
		y => $y,
	);

	$self->reconstruct_character_move(\%args);
	my $coords = $args{coords};

	unless (defined($coords) && length($coords) == 3) {
		my $len = defined($coords) ? length($coords) : -1;
		warning "ThanatosRO SUPPRESSED character_move: invalid coord length=$len x=$x y=$y\n";
		return;
	}

	my $msg = pack('v a3', 0x035F, $coords);

	die "Invalid ThanatosRO character_move size: " . length($msg)
		unless length($msg) == 5;

	#message("[ThanatosRO] 035F character_move x=$x y=$y coords=" . unpack('H*', $coords) . " raw=" . unpack('H*', $msg) . "\n");

	$self->sendToServer($msg);
}











# Inherited sendLook() uses reconstruct(), which is truncated by the external
# packet-length table. The 2017-06-14b layout is 087E + head(v) + body(C).
#sub sendLook {
#	my ($self, $body, $head) = @_;
#
#	$body = 0 unless defined $body;
#	$head = 0 unless defined $head;
#
#	my $msg = pack('v v C', 0x087E, $head, $body);
#	die "Invalid ThanatosRO actor_look_at size: " . length($msg)
#		unless length($msg) == 5;
#
#	$self->_oro_send_raw(
#		"087E actor_look_at head=$head body=$body",
#		$msg
#	);
#
#	# Preserve the state update performed by Network::Send::sendLook().
#	if (defined $Globals::char) {
#		@{$Globals::char->{look}}{qw(body head)} = ($body, $head);
#	}
#}


#sub sendLook {
#	my ($self, $body, $head) = @_;
#
#	$body = 0 unless defined $body;
#	$head = 0 unless defined $head;
#
#	#message("[ThanatosRO] SUPPRESSED 087E actor_look_at " . "head=$head body=$body\n");
#
#	return;
#}


sub sendLook {
    my ($self, $body, $head) = @_;
    return;
}





# Only send item_take for an ID that was actually observed in an 084B
# item_appeared packet. This prevents binIDs or small numeric indexes from
# being transmitted as ground-item IDs.
sub sendTake {
	my ($self, $itemID) = @_;

	my $len = defined($itemID) ? length($itemID) : -1;
	my $hex = (defined($itemID) && $len > 0) ? unpack('H*', $itemID) : '<undefined>';
	#message "ThanatosRO sendTake requested ID=$hex len=$len\n", 'sendPacket';

	unless (defined($itemID) && length($itemID) == 4) {
		warning "ThanatosRO SUPPRESSED item_take: invalid ID length=$len\n";
		return;
	}

	unless (exists $Network::Receive::kRO::RagexeRE_ThanatosRO_2026_08_04::ORO_GROUND_ITEM_IDS{$itemID}) {
		warning "ThanatosRO SUPPRESSED item_take: ID=$hex was not observed in item_appeared\n";
		return;
	}

	my $msg = pack('v a4', 0x08AD, $itemID);
	die "Invalid ThanatosRO item_take size: " . length($msg)
		unless length($msg) == 6;

	$self->_oro_send_raw("08AD item_take ID=$hex", $msg);
}


# Confirmed from official-client Fly Wing captures:
#   091B + level(v) + skillID(v) + targetID(a4), 10 bytes total.
# Fly Wing first sends item_use 0439. After the server grants AL_TELEPORT,
# the client sends level=1, skillID=26 and the character accountID as targetID.
# Do not use reconstruct() because this installation truncates 091B to 6 bytes.
#sub sendSkillUse {
#	my ($self, $ID, $lv, $targetID) = @_;
#
#	my %args;
#	Plugins::callHook('packet_pre/sendSkillUse', \%args);
#	if ($args{return}) {
#		$self->sendToServer($args{msg}) if defined $args{msg};
#		return;
#	}
#
#	$ID = 0 unless defined $ID;
#	$lv = 0 unless defined $lv;
#
#	unless (defined($targetID) && length($targetID) == 4) {
#		my $len = defined($targetID) ? length($targetID) : -1;
#		warning "ThanatosRO SUPPRESSED skill_use: invalid targetID length=$len skillID=$ID level=$lv\n";
##		return;
#	}
#
#	my $msg = pack('v v v a4', 0x091B, $lv, $ID, $targetID);
#	die "Invalid ThanatosRO skill_use size: " . length($msg)
#		unless length($msg) == 10;
#		
#	message("[ThanatosRO] 083C raw=" . unpack('H*', $msg) . "\n");
#	
#	$self->sendToServer($msg);
#}






sub sendSkillUse {
    my ($self, $ID, $lv, $targetID) = @_;

    $ID = 0 unless defined $ID;
    $lv = 0 unless defined $lv;

    unless (defined($targetID) && length($targetID) == 4) {
        my $len = defined($targetID) ? length($targetID) : -1;

        warning("[ThanatosRO] SUPPRESSED skill_use: " . "targetID invalido len=$len\n");

        return;
    }

    # Cliente oficial ThanatosRO:
    # 0438 + level(v) + skillID(v) + targetID(a4)
    my $msg = pack('v v v a4', 0x0438, $lv, $ID, $targetID);

    die "Invalid ThanatosRO skill_use size: " . length($msg)
        unless length($msg) == 10;

    #message("[ThanatosRO] SEND 0438 skill_use " . "skillID=$ID lv=$lv target=" . unpack('H*', $targetID) . " raw=" . unpack('H*', $msg) . "\n");

    $self->sendToServer($msg);
}















# Confirmed from ThanatosRO_storage.pcapng - 2026-09-20:
#   0364 + inventory index (a2) + amount (V), 8 bytes total.
#
# Example:
#   64 03 13 00 01 00 00 00
#   opcode = 0364
#   inventory index = 0x0013
#   amount = 1
sub sendStorageAdd {
	my ($self, $ID, $amount) = @_;

	# This capture confirms only the normal personal Kafra storage packet.
	# Preserve the inherited behavior for guild storage until it is captured.
	if (($Globals::config{storageAuto_type} || 0) == 1) {
		warning "ThanatosRO guild_storage_item_add is not confirmed; using inherited sender.\n";
		return $self->SUPER::sendStorageAdd($ID, $amount);
	}

	my $id_len = defined($ID) ? length($ID) : -1;
	unless (defined($ID) && $id_len == 2) {
		warning "ThanatosRO SUPPRESSED storage_item_add: invalid inventory ID length=$id_len\n";
		return;
	}

	$amount = defined($amount) ? int($amount) : 0;
	if ($amount <= 0) {
		warning "ThanatosRO SUPPRESSED storage_item_add: invalid amount=$amount\n";
		return;
	}

	#my $msg = pack('v a2 V', 0x0879, $ID, $amount);
	#die "Invalid ThanatosRO storage_item_add size: " . length($msg)
	#	unless length($msg) == 8;
	#
	#$self->_oro_send_raw(
	#	"0879 storage_item_add ID=" . unpack('H*', $ID) . " amount=$amount",
	#	$msg
	#);
	
	
	
	my $msg = pack('v a2 V', 0x0364, $ID, $amount);
	die "Invalid ThanatosRO storage_item_add size: " . length($msg)
		unless length($msg) == 8;

	$self->_oro_send_raw(
		"0364 storage_item_add ID=" . unpack('H*', $ID) . " amount=$amount",
		$msg
	);
	
}


# Confirmed from oro_cliente_storage_get.pcapng:
#   023B + storage index (a2) + amount (V), 8 bytes total.
# Example captured from the official client:
#   3B 02 15 00 24 00 00 00
#   opcode=023B, index=21, amount=36.
#
# openkore_storage_get.pcapng showed the inherited reconstruct() path sending
# only "3B 02" (2 bytes), so this method bypasses reconstruct() exactly like
# sendStorageAdd() does for shuffled packet 0879.
sub sendStorageGet {
	my ($self, $ID, $amount) = @_;

	# Only normal personal Kafra storage was confirmed in the capture.
	# Preserve inherited behavior for guild storage until it is captured.
	if (($Globals::config{storageAuto_type} || 0) == 1) {
		warning "ThanatosRO guild_storage_item_remove is not confirmed; using inherited sender.\n";
		return $self->SUPER::sendStorageGet($ID, $amount);
	}

	my $id_len = defined($ID) ? length($ID) : -1;
	unless (defined($ID) && $id_len == 2) {
		warning "ThanatosRO SUPPRESSED storage_item_remove: invalid storage ID length=$id_len\n";
		return;
	}

	$amount = defined($amount) ? int($amount) : 0;
	if ($amount <= 0) {
		warning "ThanatosRO SUPPRESSED storage_item_remove: invalid amount=$amount\n";
		return;
	}

	my $msg = pack('v a2 V', 0x023B, $ID, $amount);
	die "Invalid ThanatosRO storage_item_remove size: " . length($msg)
		unless length($msg) == 8;

	$self->_oro_send_raw(
		"023B storage_item_remove index=" . unpack('v', $ID) .
		" ID=" . unpack('H*', $ID) .
		" amount=$amount",
		$msg
	);
}



sub sendDrop {
    my ($self, $ID, $amount) = @_;

    my $id_len = defined($ID) ? length($ID) : -1;
    unless (defined($ID) && $id_len == 2) {
        warning "ThanatosRO SUPPRESSED item_drop: invalid inventory ID length=$id_len\n";
        return;
    }

    $amount = defined($amount) ? int($amount) : 0;
    if ($amount <= 0 || $amount > 0xFFFF) {
        warning "ThanatosRO SUPPRESSED item_drop: invalid amount=$amount\n";
        return;
    }

    my $msg = pack('v a2 v', 0x0367, $ID, $amount);

    die "Invalid ThanatosRO item_drop size: " . length($msg)
        unless length($msg) == 6;

    $self->_oro_send_raw(
        "0367 item_drop index=" . unpack('v', $ID) .
        " ID=" . unpack('H*', $ID) .
        " amount=$amount",
        $msg
    );
}




sub sendPACRResponse {
    my ($self, $challenge, $selected_item, $token) = @_;

    # O token que observamos possui 32 caracteres ASCII.
    $token = substr($token, 0, 32);

    my $msg = pack(
        'v v a4 v V V a33',
        0x7FF3,                # opcode
        51,                    # packet length
        'PACR',                # magic
        1,                     # type=response
        $challenge,            # challenge ID recebido
        $selected_item,        # item escolhido
        $token . "\0"          # token de 32 bytes + NUL
    );

    message("[PACR] SEND challenge=$challenge " . "selected_item=$selected_item " . "token=$token " . "len=" . length($msg) . " raw=" . unpack('H*', $msg) . "\n"), 'success';

    $self->sendToServer($msg);
}


sub sendAckPACRResponse {
    my ($self, $challenge, $token) = @_;

    # O token que observamos possui 32 caracteres ASCII.
    $token = substr($token, 0, 32);

    my $msg = pack(
        'v v a4 v V V a33',
        0x7FF3,                # opcode
        51,                    # packet length
        'PACR',                # magic
        3,                     # type=ack
        $challenge,            # challenge ID recebido
        0,        			   # value 0
        $token . "\0"          # token de 32 bytes + NUL
    );
	
	
	# Valida se o pacote foi construído com o tamanho esperado.
    unless (length($msg) == 51) {
        warning sprintf("[PACR] ACK invalido: tamanho=%u esperado=51\n", length($msg));
        return;
    }
	

    message("[PACR] SEND challenge=$challenge " . "ack=sent " . "token=$token " . "len=" . length($msg) . " raw=" . unpack('H*', $msg) . "\n"), 'success';

    $self->sendToServer($msg);
}


1;
