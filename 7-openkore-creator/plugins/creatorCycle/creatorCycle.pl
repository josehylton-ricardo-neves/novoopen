# CreatorCycle v1.2 - derived from ChampionCycle v10.10
# Cheffenia only; uses native OpenKore attackSkillSlot for repeated ranged skills.
package CreatorCycle;

use strict;
use warnings;
use Time::HiRes qw(time);
use Plugins;
use Globals qw(%config %talk $char $field $net $npcsList $messageSender $monstersList);
use Utils qw(calcPosition blockDistance);
use AI;
use Commands;
use Network;
use Task;
use Task::TalkNPC;
use Log qw(message warning);

my $PLUGIN = 'CreatorCycle';
my $hooks;
my $state = 'IDLE';
my $next_at = 0;
my $deadline = 0;
my $step = 0;
my $npc_task;
my $attempt = 0;
my $go_attempt = 0;
my $failures = 0;
my $enabled_before = 0;
my $cheffenia_before = '';
my $respawn_at = 0;
my $buff_wait_deadline = 0;
# A lista de NPCs pode chegar DEPOIS do pacote de mudanca de mapa.
# Aguardar o ator aparecer, sem iniciar rota nem abortar imediatamente.
my $awaiting_visible_npc = '';
# Dialogo dinamico: so e usado no modo Cheffenia.
my $entry_id;
my $entry_event = '';
my $entry_event_at = 0;
my @entry_choices;
my $entry_action_count = 0;
my $entry_menu_count = 0;
my $entry_sent_payment = 0;
my $entry_payment_zeny_before;
my $entry_closed = 0;
my %payment_guard_until; # Hold por dificuldade, durante a sessao do plugin
my $entry_selected_mode = '';
my $entry_confirmed_payment = 0;
my $entry_retries = 0;
my $entry_start_zeny;
# v10.5: recuperacao segura depois do Terror Acido em Cheffenia.
my $status_recovery_deadline = 0;
my $status_recovery_name = '';
my $healer_recovery_since = 0;
my $healer_recovery_step = -1;
my $healer_click_attempts = 0;
my $healer_retry_at = 0;
# Hard: controlador exclusivo de combate; IA manual executa ataque/rota/teleporte.
my $hard_target;
my $hard_target_since = 0;
my $hard_wait_map = 0;
my $hard_ready_at = 0;
my $hard_tp_attempts = 0;
my $hard_last_scan = 0;
my $hard_queue_busy_since = 0;



sub cfg {
    my ($key, $fallback) = @_;
    return (defined $config{$key} && $config{$key} ne '')
        ? $config{$key} : $fallback;
}
sub flag {
    my ($key, $fallback) = @_;
    return cfg($key, $fallback) =~ /^(?:1|yes|true|on)$/i ? 1 : 0;
}
sub num {
    my ($key, $fallback, $minimum) = @_;
    my $v = cfg($key, $fallback);
    return $fallback if $v !~ /^\d+(?:\.\d+)?$/;
    return $v < $minimum ? $minimum : $v;
}
sub info { message "[$PLUGIN] $_[0]\n", 'success'; }
sub notice { warning "[$PLUGIN] $_[0]\n"; }
sub transition {
    my ($to, $wait) = @_;
    $buff_wait_deadline = 0 if $to ne 'WAIT_BUFFS';
    $state = $to;
    $next_at = time + ($wait || 0);
    #info("Estado => $state") if flag('creatorCycleDebug', 0);
}
# A selecao de modo so altera NPCs, mapa de farm e comando de retorno.
# Todas as etapas de Zen/Furia/Zen, hooks e delays sao compartilhadas.
sub cheffenia_mode { return 1; }
sub npc_location_key {
    my ($which) = @_;
    return cheffenia_mode()
        ? ($which eq 'healer' ? 'creatorCycleCheffeniaHealer'
                                 : 'creatorCycleCheffeniaEntryNpc')
        : ($which eq 'healer' ? 'creatorCycleHealer'
                                 : 'creatorCycleTeleporter');
}
sub npc_sequence_key {
    my ($which) = @_;
    return cheffenia_mode()
        ? ($which eq 'healer' ? 'creatorCycleCheffeniaHealerSequence'
                                 : 'creatorCycleCheffeniaEntrySequence')
        : ($which eq 'healer' ? 'creatorCycleHealerSequence'
                                 : 'creatorCycleTeleporterSequence');
}
sub healer_direct {
    return cheffenia_mode()
        ? flag('creatorCycleCheffeniaHealerDirect', 1)
        : flag('creatorCycleHealerDirect', 1);
}
# Em Prontera, NPC visivel na lista de atores pode ser clicado sem rota.
# Este modo evita usar o campo de navegacao para tentar chegar ate o NPC.
# Visibilidade nao garante que o servidor aceite a interacao a distancia.
sub cheffenia_click_visible { return cheffenia_mode() && flag('creatorCycleCheffeniaClickVisible', 1); }
sub cheffenia_visible_only { return cheffenia_click_visible() && flag('creatorCycleCheffeniaVisibleOnly', 0); }
sub find_visible_npc {
    my ($which) = @_;
    my ($map, $x, $y) = npc_spec($which);
    return unless defined $map && current_map() eq $map;
    my $list = eval { $npcsList->getItems() };
    return unless $list && ref($list) eq 'ARRAY';
    for my $npc (@$list) {
        next unless $npc;
        my $pos = $npc->{pos} || $npc->{pos_to};
        next unless $pos && defined($pos->{x}) && defined($pos->{y});
        return $npc if $pos->{x} == $x && $pos->{y} == $y;
    }
    return;
}
# Conversa autonoma para Cheffenia. Nao usa sequencia fixa que confunde
# "Entrar na Cheffenia" (passe ativo, indice 0) com "Entrar com Passe"
# (passe vencido, indice 0). Em ambos os casos o servidor e autoridade.
sub reset_entry_dialog {
    $entry_id = undef;
    $entry_event = '';
    $entry_event_at = 0;
    @entry_choices = ();
    $entry_action_count = 0;
    $entry_menu_count = 0;
    $entry_sent_payment = 0;
    $entry_selected_mode = '';
    $entry_confirmed_payment = 0;
    $entry_payment_zeny_before = undef;
    $entry_closed = 0;
    $entry_start_zeny = undef;
}
sub start_cheffenia_dialog {
    my $npc = find_visible_npc('teleporter');
    if (!$npc || !defined $npc->{ID}) {
        wait_for_visible_npc('teleporter');
        return 0;
    }
    clear_npc();
    reset_entry_dialog();
    $entry_id = $npc->{ID};
    $entry_start_zeny = $char->{zeny} if $char;
    my $timeout = num('creatorCycleCheffeniaEntryTimeout', 40, 5);
    $deadline = time + $timeout;
    transition('CHEFFENIA_DIALOG', 0);
    my $ok = eval { $npc->sendTalk(); 1 };
    if (!$ok) {
        stop_with_error("Falha ao conversar com Guardiao da Cheffenia: $@");
        return 0;
    }
    info('Guardiao: verificando acesso da Cheffenia (' . farm_map() . ').')
        if flag('creatorCycleDebug', 0);
    return 1;
}

# Eventos do NPC; as respostas vem de Globals::talk{responses}, ja
# processadas pelo receiver do OpenKore. A acao so e enviada no mainLoop.
sub on_cheffenia_dialog_event {
    my ($hook, $args) = @_;
    return unless flag('creatorCycle', 0) && cheffenia_mode();
    return unless $state eq 'CHEFFENIA_DIALOG' && defined $entry_id;
    return unless current_map() eq city_map();
    if (defined $talk{ID} && $talk{ID} ne $entry_id) { return; }
    if (ref($args) eq 'HASH' && defined $args->{ID} && $args->{ID} ne $entry_id) { return; }

    if ($hook eq 'npc_talk_responses') {
        my $responses = $talk{responses};
        $responses = $args->{responses} if ref($responses) ne 'ARRAY'
                    && ref($args) eq 'HASH';
        if (!$responses || ref($responses) ne 'ARRAY') {
            stop_with_error('NPC de Cheffenia abriu menu sem lista de respostas reconhecida.');
            return;
        }
        @entry_choices = @$responses;
        $entry_event = 'menu';
        $entry_menu_count++;
    } elsif ($hook eq 'packet/npc_talk_continue') {
        $entry_event = 'continue';
    } elsif ($hook eq 'npc_talk_done') {
        # Um NPC pode fechar a conversa imediatamente antes de trocar o mapa.
        # Nao abortar no proprio pacote; conceder 3s para a transicao.
        $entry_event = 'closed';
        $entry_closed = 1;
        $deadline = time + 3 if $deadline > time + 3;
    } else {
        return;
    }
    $entry_event_at = time;
}

sub choice_index {
    my ($pattern) = @_;
    for my $i (0 .. $#entry_choices) {
        my $option = $entry_choices[$i];
        return $i if defined($option) && $option =~ $pattern;
    }
    return undef;
}
sub entry_response {
    my ($choice, $why) = @_;
    if (++$entry_action_count > 18) {
        stop_with_error('Menu de Cheffenia excedeu o numero seguro de interacoes.');
        return;
    }
    my $id = $entry_id;
    $entry_event = '';
    @entry_choices = ();
    my $ok = eval { $messageSender->sendTalkResponse($id, $choice + 1); 1 };
    if (!$ok) {
        stop_with_error("Erro enviando resposta ao Guardiao: $@");
        return;
    }
    info("Cheffenia: $why (opcao $choice).") if flag('creatorCycleDebug', 0);
}
sub cheffenia_expected_price { return hard_mode() ? 5000000 : 2000000; }
sub cheffenia_config_price { return num('creatorCycleCheffeniaPriceZeny', cheffenia_expected_price(), 1); }
sub check_zeny_cost {
    my ($label) = @_;
    my $price = cheffenia_config_price();
    return 0 if $price != cheffenia_expected_price();
    # Opcao de pagamento inteira, sem texto adicional ou custo ambiguo.
    my ($shown) = $label =~ /^\s*(?:\|\s*\|\s*)?Entrar\s+com\s+Zeny\s*\[\s*([0-9]+(?:[.,][0-9]{3})*)\s*z\s*\]\s*$/i;
    return 0 unless defined $shown;
    $shown =~ s/[.,]//g;
    return $shown == $price ? 1 : 0;
}
sub handle_cheffenia_menu {
    # v10.8: menu novo tem "Entrar no Modo ..." e acesso rapido opcional.
    # Aceitar acentos em texto decodificado ou em bytes UTF-8.
    # A selecao e por texto inteiro; nao selecionar menus informativos.
    my $prefix = qr/^\s*(?:\|\s*\|\s*)?/;
    my $easy_name = qr/F.{1,2}cil/i;
    my $hard_name = qr/Dif.{1,2}cil/i;
    my $quick_prefix = qr/Acesso\s+R.{1,2}pido\s*-\s*Modo\s+/i;
    my $quick_easy = choice_index(qr/$prefix$quick_prefix$easy_name\s*\([^()\r\n]+\)\s*$/i);
    my $quick_hard = choice_index(qr/$prefix$quick_prefix$hard_name\s*\([^()\r\n]+\)\s*$/i);
    my $quick = hard_mode() ? $quick_hard : $quick_easy;
    if (defined($quick) && flag('creatorCycleCheffeniaQuickEntry', 1)) {
        # Acesso rapido usa a ultima area registrada pelo servidor.
        return entry_response($quick, hard_mode() ? 'acesso rapido - Modo Dificil' : 'acesso rapido - Modo Facil');
    }
    my $easy = choice_index(qr/$prefix(?:Entrar\s+no\s+)?Modo\s+$easy_name\s*\(\s*bossnia_01\s*\)\s*$/i);
    my $hard = choice_index(qr/$prefix(?:Entrar\s+no\s+)?Modo\s+$hard_name(?:\s*\(\s*bossnia_02\s*\))?\s*$/i);
    if (defined($easy) || defined($hard) || defined($quick_easy) || defined($quick_hard)) {
        my $selected = hard_mode() ? $hard : $easy;
        return stop_with_error('Modo solicitado nao encontrado no menu do Guardiao (acesso rapido de outro modo nao sera usado).') unless defined $selected;
        $entry_selected_mode = farm_map();
        return entry_response($selected, hard_mode() ? 'selecionou Modo Dificil' : 'selecionou Modo Facil');
    }
    my $area = num('creatorCycleCheffeniaEntryArea', 0, 0);
    if ($area > 3) { return stop_with_error('creatorCycleCheffeniaEntryArea aceita apenas 0 a 3'); }
    my $area_index = choice_index(qr/Teleporte\s*[1-4]/i);
    if (defined $area_index) {
        my $number = $area + 1;
        my $index = choice_index(qr/Teleporte\s*$number\b/i);
        return stop_with_error('Area de entrada configurada nao apareceu no menu') unless defined $index;
        return entry_response($index, 'selecionou area ' . ($area+1));
    }
    # Acesso de 2 horas ATIVO: entrada nao cobra nada. Nunca escolher o item Passe.
    my $active = choice_index(qr/Entrar\s+na\s+Cheff/i);
    if (defined $active) {
        return entry_response($active, 'acesso ativo, entrando sem novo pagamento');
    }
    # Acesso VENCIDO: selecionar SOMENTE o preco exato em Zeny.
    my $pay = choice_index(qr/Entrar\s+com\s+Zeny/i);
    if (defined $pay) {
        return stop_with_error('Pagamento recusado; modo solicitado nao foi selecionado neste dialogo.')
            if $entry_selected_mode ne farm_map();
        unless (flag('creatorCycleCheffeniaAutoPayZeny', 0)) {
            return stop_with_error('Acesso vencido. Ative creatorCycleCheffeniaAutoPayZeny 1 para pagar com Zeny.');
        }
        my $mode = farm_map();
        if ($entry_sent_payment || time < ($payment_guard_until{$mode} || 0)) {
            return stop_with_error('Pagamento ja solicitado para ' . $mode . ' neste periodo; nao repetirei a cobranca.');
        }
        my $label = $entry_choices[$pay];
        unless (check_zeny_cost($label)) {
            return stop_with_error('Preco nao confere com o configurado: ' . $label);
        }
        my $price = cheffenia_config_price();
        if (!$char || !defined($char->{zeny}) || $char->{zeny} < $price) {
            return stop_with_error('Zeny insuficiente ou nao confirmado para pagar Cheffenia.');
        }
        # Reservar a tentativa ANTES do envio. Nao repete cobranca
        # em caso de resposta incerta na mesma sessao do plugin.
        $entry_sent_payment = 1;
        $entry_payment_zeny_before = $char->{zeny};
        $payment_guard_until{$mode} = time + (hard_mode() ? 7200 : num('creatorCycleCheffeniaPassDurationSeconds', 7200, 60));
        info("Cheffenia: acesso vencido; selecionando entrada por $price Zeny UMA VEZ.");
        return entry_response($pay, 'tentativa unica de pagamento por Zeny');
    }
    # Pode haver uma confirmacao apos selecionar "Entrar com Zeny".
    # Somente aceitar opcoes afirmativas enquanto estamos neste caminho.
    if ($entry_sent_payment) {
        my $yes = choice_index(qr/^\s*(?:\|\s*\|\s*)?(?:Sim\b|Confirmar\b|Pagar\b|Aceitar\b)/i);
        if (defined $yes) {
            return stop_with_error('Confirmacao de pagamento repetida; verificacao manual necessaria.') if $entry_confirmed_payment;
            if (hard_mode()) {
                return stop_with_error('Hard: confirmacao de pagamento ainda nao validada; confira o menu manualmente.');
            }
            $entry_confirmed_payment = 1;
            return entry_response($yes, 'confirmacao da tentativa de pagamento');
        }
    }
    notice('Hard: opcoes recebidas: ' . join(' | ', @entry_choices)) if hard_mode();
    stop_with_error('Menu inesperado do Guardiao. Por seguranca nao selecionei opcoes nem repeti pagamento.');
}
sub retry_cheffenia_entry {
    my ($why) = @_;
    if ($entry_sent_payment || $entry_confirmed_payment) {
        return stop_with_error("$why; pagamento solicitado sem confirmacao; confira o saldo/acesso manualmente.");
    }
    if (defined($entry_start_zeny) && $char && defined($char->{zeny})
        && $char->{zeny} < $entry_start_zeny) {
        return stop_with_error("$why; saldo diminuiu durante o dialogo; confira manualmente.");
    }
    my $limit = int(num('creatorCycleCheffeniaEntryMaxRetries', 3, 0));
    return stop_with_error("$why; repeticao automatica desativada.")
        unless flag('creatorCycleCheffeniaEntryAutoRetry', 1);
    return stop_with_error("$why; limite de $limit nova(s) tentativa(s) atingido.")
        if $entry_retries >= $limit;
    return stop_with_error("$why; outro NPC esta em conversa.")
        if defined($talk{ID}) && defined($entry_id) && $talk{ID} ne $entry_id;
    # Cancelamento normal do NPC, apenas se o dialogo ainda nao fechou.
    # Nao seleciona resposta de menu nem envia pagamento.
    if (!$entry_closed && defined($entry_id)) {
        my $ok = eval { $messageSender->sendTalkCancel($entry_id); 1 };
        return stop_with_error("$why; falha cancelando dialogo: $@") unless $ok;
    }
    ++$entry_retries;
    clear_npc();
    reset_entry_dialog();
    quiet_ai();
    my $delay = num('creatorCycleCheffeniaEntryRetryDelay', 2, 0.5);
    notice("$why; nova tentativa $entry_retries/$limit em ${delay}s (sem pagamento pendente).");
    transition('ENTRY_RETRY_WAIT', $delay);
}

sub check_cheffenia_dialog {
    return entered_farm() if current_map() eq farm_map();
    return stop_with_error('Saiu de Prontera durante o dialogo sem entrar na Cheffenia')
        if current_map() ne city_map();
    if (time >= $deadline) {
        return retry_cheffenia_entry($entry_closed ? 'Guardiao encerrou o dialogo sem entrada confirmada' : 'Timeout do dialogo da Cheffenia');
    }
    return if !$entry_event;
    return if time < $entry_event_at + num('creatorCycleCheffeniaTalkDelay', 0.45, 0);
    if ($entry_event eq 'menu') { return handle_cheffenia_menu(); }
    if ($entry_event eq 'continue') {
        if (++$entry_action_count > 18) {
            return stop_with_error('Excesso de paginas do NPC da Cheffenia.');
        }
        $entry_event = '';
        my $id = $entry_id;
        my $ok = eval { $messageSender->sendTalkContinue($id); 1 };
        return stop_with_error("Erro ao continuar dialogo da Cheffenia: $@") unless $ok;
        return;
    }
    if ($entry_event eq 'closed') { return; } # aguarda eventual mapa
}

sub npc_position_text {
    my $p = $char && ($char->{pos} || $char->{pos_to});
    return $p && defined($p->{x}) && defined($p->{y})
        ? "($p->{x},$p->{y})" : '(indefinida)';
}

# Aguarda um NPC de Prontera ficar disponivel na lista de atores.
# Usado tanto no primeiro ciclo quanto em cada retorno de @go prontera.
sub wait_for_visible_npc {
    my ($which) = @_;
    my ($map, $x, $y) = npc_spec($which);
    return 0 unless defined $map && current_map() eq $map;
    $awaiting_visible_npc = $which;
    my $timeout = num('creatorCycleCheffeniaNpcLoadTimeout', 12, 1);
    $deadline = time + $timeout;
    AI::clear('route');
    info("NPC $which em ($x,$y) ainda nao apareceu apos troca de mapa; aguardando ate $timeout s (sem rota).")
        if flag('creatorCycleDebug', 0);
    transition('WAIT_NPC_VISIBLE', 0);
    return 1;
}

sub healer_click_only {
    return cheffenia_mode()
        ? flag('creatorCycleCheffeniaHealerClickOnly', 1)
        : flag('creatorCycleHealerClickOnly', 1);
}
sub teleporter_direct {
    return cheffenia_mode()
        ? flag('creatorCycleCheffeniaEntryDirect', 0)
        : flag('creatorCycleTeleporterDirect', 1);
}
sub go_command {
    return cheffenia_mode()
        ? cfg('creatorCycleCheffeniaGoCommand', '@go prontera')
        : cfg('creatorCycleGoCommand', '@go jawaii');
}
sub farm_map {
    # No modo Cheffenia, o mapa precisa coincidir com lockMap nativo.
    # No fluxo padrao permanece a configuracao original do usuario.
    return lc cfg('creatorCycleCheffeniaMap', 'bossnia_01') if cheffenia_mode();
    return lc cfg('lockMap', '');
}
sub current_map {
    return '' if !$field;
    my $name = eval { $field->baseName };
    return lc($name || '');
}
# Formato do NPC: mapa x y. A conversa sempre ocorre no mapa atual.
sub npc_spec {
    my ($which) = @_;
    my $raw = cfg(npc_location_key($which), '');
    $raw =~ s/^\s+|\s+$//g;
    return unless $raw =~ /\A([a-zA-Z0-9_]+)\s+(\d+)\s+(\d+)\z/;
    return (lc($1), 0 + $2, 0 + $3);
}
sub city_map {
    my ($map) = npc_spec('healer');
    return $map || '';
}
sub check_config {
    if (flag('championCycle', 0)) { notice('Desative championCycle nesta instalacao.'); return 0; }
    if (cfg('lockMap', '') eq '') {
        notice('Configure lockMap nativo do OpenKore antes de ativar.');
        return 0;
    }
    if (cheffenia_mode() && lc(cfg('lockMap', '')) ne farm_map()) {
        notice('Cheffenia: lockMap deve ser igual a creatorCycleCheffeniaMap (' . farm_map() . ').');
        return 0;
    }
    return 0 unless farm_map() =~ /\A(?:bossnia_01|bossnia_02)\z/;
    if (!flag('creatorCycleCheffeniaSmartEntry', 1)) {
        notice('CreatorCycle exige SmartEntry 1.'); return 0;
    }
    if (flag('creatorCycleCheffeniaAutoPayZeny', 0) && cheffenia_config_price() != cheffenia_expected_price()) {
        notice('Preco divergente do modo selecionado.'); return 0;
    }
    if (cfg('attackUseWeapon', 1) != 0) {
        notice('Configure attackUseWeapon 0 para usar somente a habilidade.'); return 0;
    }
    my $skill_id = num('creatorCycleSkillID', 230, 1);
    my %handles = (230 => 'AM_ACIDTERROR', 490 => 'CR_ACIDDEMONSTRATION');
    my $handle = $handles{$skill_id} // '';
    my $skill_ok = 0;
    for (my $i = 0; exists $config{"attackSkillSlot_$i"}; $i++) {
        my $key = "attackSkillSlot_$i";
        next if flag("${key}_disabled", 0);
        my $value = uc cfg($key, '');
        if ($value ne "$skill_id" && (!$handle || $value ne $handle)) {
            notice('Desative outros attackSkillSlot no Creator: ' . $value); return 0;
        }
        next if hard_mode() && cfg("${key}_manualAI", 0) !~ /^(?:1|2)$/;
        next if num("${key}_maxUses", 0, 0) != 0;
        $skill_ok = 1;
    }
    unless ($skill_ok) {
        notice('Configure attackSkillSlot da habilidade, manualAI 2 e maxUses 0.'); return 0;
    }
    for my $name (qw(healer teleporter)) {
        my $key = npc_location_key($name);
        my @location = npc_spec($name);
        if (@location != 3) {
            notice("Configure $key no formato 'mapa x y', ex.: prontera 150 150");
            return 0;
        }
        if ($location[1] > 999 || $location[2] > 999 ||
            (cheffenia_mode() && (!$location[1] || !$location[2]))) {
            notice("Coordenadas invalidas em $key.");
            return 0;
        }
    }
    my ($healer_map) = npc_spec('healer');
    my ($teleporter_map) = npc_spec('teleporter');
    if ($healer_map ne $teleporter_map) {
        notice('Healer e NPC de entrada devem estar no mesmo mapa.');
        return 0;
    }
    if (cheffenia_mode() && $healer_map ne 'prontera') {
        notice('Modo Cheffenia: configure o healer e a entrada em prontera.');
        return 0;
    }
    if ($healer_map eq farm_map()) {
        notice('O mapa dos NPCs e o lockMap de farm devem ser diferentes.');
        return 0;
    }
    # A chave legada so se aplica ao fluxo normal de Jawaii.
    if (!cheffenia_mode() && cfg('creatorCycleCityMap', '') ne '' &&
        lc(cfg('creatorCycleCityMap', '')) ne $healer_map) {
        notice('creatorCycleCityMap antigo difere do mapa do healer. Remova ou corrija.');
        return 0;
    }
    for my $which (qw(healer teleporter)) {
        next if $which eq 'teleporter' && cheffenia_mode()
             && flag('creatorCycleCheffeniaSmartEntry', 1);
        my $key = npc_sequence_key($which);
        my $seq = cfg($key, '');
        if ($seq !~ /\S/ || $seq !~ /\A(?:c|n|x|k|r\d+|w\d+)(?:\s+(?:c|n|x|k|r\d+|w\d+))*\z/i) {
            notice("Sequencia $key invalida; use c, n, x, r0, r1, w1 etc.");
            return 0;
        }
    }
    my $go = go_command();
    if ($go =~ /[\r\n;]/ || $go !~ /^\s*(?:c\s+)?\@\S+(?:\s+[^\s;]+)*\s*$/) {
        notice('Comando @go invalido para o modo selecionado.');
        return 0;
    }
    return 1;
}
# Statuses no OpenKore podem ser armazenados como BODYSTATE_FREEZING,
# 'state: BODYSTATE_FREEZING' ou EFST_BODYSTATE_FREEZING.
# Verifica as chaves do proprio personagem, nao textos do console.
sub hard_strip_status {
    return '' unless $char && ref($char->{statuses}) eq 'HASH';
    for my $status (keys %{$char->{statuses}}) {
        return $status if $status =~ /strip[_ ]?(?:weapon|shield|armor|helm)/i;
    }
    return '';
}
sub incapacitating_status {
    my $strip = hard_mode() ? hard_strip_status() : '';
    return $strip if $strip;
    return '' unless $char && ref($char->{statuses}) eq 'HASH';
    for my $status (keys %{$char->{statuses}}) {
        return $status if $status =~ /BODYSTATE_(?:FREEZING|STUN|SLEEP|STONECURSE(?:_ING)?)(?:\b|$)/i;
        return $status if $status =~ /(?:HEALTHSTATE_SILENCE|EFST_SILENCE)(?:\b|$)/i;
    }
    return '';
}

# v1.1: verificar os efeitos confirmados pelo servidor, nao o texto do log.
# Aceita o handle EFST e o nome exibido pela tabela inglesa.
sub song_active {
    my ($handle, $name) = @_;
    return 0 unless $char && ref($char->{statuses}) eq 'HASH';
    for my $key (keys %{$char->{statuses}}) {
        return 1 if lc($key) eq lc($handle) || lc($key) eq lc($name);
    }
    return 0;
}
sub missing_buffs {
    my ($phase) = @_;
    # Retorno habilitado tambem exige o buff na entrada, evitando entrar/sair em loop.
    my $bragi = flag('creatorCycleReturnOnBragiEnd', 1)
        || ($phase ne 'return' && flag('creatorCycleRequireBragi', 1));
    my $service = flag('creatorCycleReturnOnServiceForYouEnd', 1)
        || ($phase ne 'return' && flag('creatorCycleRequireServiceForYou', 1));
    my @missing;
    push @missing, 'Poem of Bragi' if $bragi
        && !song_active('EFST_POEMBRAGI', 'Poem of Bragi');
    push @missing, 'Service For You' if $service
        && !song_active('EFST_SERVICEFORYOU', 'Service For You');
    return join(', ', @missing);
}
sub begin_buff_wait {
    my ($missing) = @_;
    quiet_ai();
    my $limit = num('creatorCycleBuffWaitTimeout', 60, 0);
    $buff_wait_deadline = $limit ? time + $limit : 0;
    info('Aguardando buffs em Prontera: ' . $missing .
        ($limit ? " (ate ${limit}s)." : ' (sem limite de espera).'));
    transition('WAIT_BUFFS', 0);
}
sub return_for_buffs {
    my ($missing) = @_;
    hard_cancel_attack();
    AI::clear('teleport');
    info("Buff ausente/expirado: $missing; retornando a Prontera.");
    restart_city('Buff ausente/expirado: ' . $missing, 0);
    return;
}
sub reset_healer_recovery {
    $healer_recovery_since = 0;
    $healer_recovery_step = -1;
    $healer_click_attempts = 0;
    $healer_retry_at = 0;
}

# Ao clicar no healer, exigir SP recuperado, nao apenas envio do clique.
# Em Cheffenia o healer cura completamente, entao 80% do SP maximo e
# uma verificacao razoavel; configuravel para servidores com outra cura.
sub healer_sp_threshold {
    my $percent = num('creatorCycleCheffeniaHealerMinSPPercent', 80, 0);
    $percent = 100 if $percent > 100;
    my $minimum = num('creatorCycleCheffeniaHealerMinSP', 100, 1);
    if ($char && defined($char->{sp_max}) && $char->{sp_max} > 0) {
        my $from_percent = int(($char->{sp_max} * $percent + 99) / 100);
        return $from_percent > $minimum ? $from_percent : $minimum;
    }
    return $minimum;
}
sub healer_sp_ready {
    return 0 unless $char && defined($char->{sp}) && $char->{sp} =~ /^\d+$/;
    return $char->{sp} >= healer_sp_threshold();
}

# Se o personagem estiver congelado, nao clicar no healer ou enviar Zen.
# Retoma do passo 0 quando o servidor remover a incapacitacao.
sub enter_status_recovery {
    my ($reason) = @_;
    clear_npc();

    reset_healer_recovery();
    $step = 0;
    $attempt = 0;
    $status_recovery_name = $reason;
    my $timeout = $reason =~ /strip/i && hard_mode()
        ? num('creatorCycleHardStripRecoveryTimeout', 220, 10)
        : num('creatorCycleCheffeniaStatusRecoveryTimeout', 90, 10);
    $status_recovery_deadline = time + $timeout;
    info("Aguardando status '$reason' terminar antes de clicar no healer/usar habilidade (ate $timeout s).")
        if flag('creatorCycleDebug', 0);
    transition('WAIT_STATUS_RECOVERY', 0);
}

sub clear_npc {
    if ($npc_task) {
        eval { $npc_task->stop() if $npc_task->getStatus() != Task::DONE; };
        $npc_task = undef;
    }
    AI::clear('NPC');
}
sub quiet_ai {
    AI::state(AI::MANUAL()) unless AI::state() == AI::OFF();
    AI::clear('attack');
    AI::clear('route');
    AI::clear('items_take', 'skill_use', 'move');
}
sub stop_with_error {
    my ($why) = @_;
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    notice("PAUSADO: $why");
    clear_npc();

    quiet_ai();
    transition('HALTED', 0);
    notice('Corrija a configuracao e mude creatorCycle de 0 para 1 para reiniciar.');
}
sub restart_city {
    my ($why, $wait) = @_;
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    clear_npc();

    quiet_ai();
    $step = 0;
    $attempt = 0;
    $go_attempt = 0;

    info("Hard: retorno para cidade - $why") if hard_mode();
    transition('GO_SEND', $wait || 0);
}
sub retry_or_fail {
    my ($why, $restart_in_city) = @_;
    $failures++;
    my $limit = num('creatorCycleMaxFailures', 5, 1);
    if ($failures >= $limit) {
        stop_with_error("$why (falhou $failures vezes)");
        return;
    }
    notice("$why; falhas acumuladas $failures/$limit");
    if ($restart_in_city) {
        restart_city($why, num('creatorCycleRetryDelay', 3, 0));
    } else {
        $attempt++;
        if ($attempt > num('creatorCycleNpcRetries', 2, 0)) {
            restart_city('NPC falhou repetidamente', num('creatorCycleRetryDelay', 3, 0));
        } else {
            clear_npc();
            transition('STEP_START', num('creatorCycleRetryDelay', 3, 0));
        }
    }
}
sub send_go {
    my $go = go_command();
    $go =~ s/^\s+|\s+$//g;
    $go = "c $go" unless $go =~ /^c\s+/i;
    Commands::run($go);
    info("Enviado: $go") if flag('creatorCycleDebug', 0);
}
sub start_npc {
    my ($which) = @_;
    my ($map, $x, $y) = npc_spec($which);
    unless (defined $map) {
        stop_with_error("Localizacao do NPC $which invalida.");
        return 0;
    }
    unless (current_map() eq $map) {
        retry_or_fail("NPC $which fica em $map, mas personagem esta em " . current_map(), 1);
        return 0;
    }
    my $seq = cfg(npc_sequence_key($which), $which eq 'healer' ? 'x' : 'c r0');
    # A lista de NPCs pode esvaziar entre a verificacao e o clique.
    if (cheffenia_visible_only() && !find_visible_npc($which)) {
        wait_for_visible_npc($which);
        return 0;
    }
    if (cheffenia_click_visible() && find_visible_npc($which)) {
        # O passo k forca ai_route DENTRO de Task::TalkNPC.
        # No modo 'clique no NPC visivel', usar x em vez de k.
        if ($seq =~ /\bk\b/i) {
            $seq =~ s/\bk\b/x/ig;
            info("NPC $which visivel: substituindo etapa k por x, sem rota.");
        }
    }
    clear_npc();
    $npc_task = Task::TalkNPC->new(
        type => 'talknpc', x => $x, y => $y, sequence => $seq
    );
    AI::queue('NPC', $npc_task);
    info("Falando com $which em $map ($x,$y), sequencia: $seq")
        if flag('creatorCycleDebug', 0);
    $deadline = time + num('creatorCycleNpcTimeout', 30, 3);
    return 1;
}
# Healer do servidor e um NPC de clique unico sem dialogo.
# Envia o pacote de clique diretamente ao ator ja visivel nas coordenadas
# configuradas, sem gerar rota. O servidor pode exigir proximidade: nesse
# caso o clique sera ignorado, e o log mostrara apenas o envio local.
sub direct_healer_click {
    my ($map, $x, $y) = npc_spec('healer');
    return stop_with_error('Healer nao configurado.') unless defined $map;
    if (current_map() ne $map) {
        retry_or_fail("Healer esta em $map, mas personagem esta em " . current_map(), 1);
        return;
    }
    my $npc = find_visible_npc('healer');
    if (!$npc) {
        # Evita erro se a entidade desapareceu entre check e sendTalk.
        if (cheffenia_visible_only()) {
            wait_for_visible_npc('healer');
        } else {
            retry_or_fail("Curandeira em $map ($x,$y) nao localizada entre os NPCs visiveis; personagem " . npc_position_text(), 0);
        }
        return;
    }
    clear_npc();
    my $ok = eval { $npc->sendTalk(); 1 };
    if (!$ok) {
        retry_or_fail("Nao foi possivel enviar o clique do healer: $@", 0);
        return;
    }
    if (cheffenia_mode()) {
        if ($healer_recovery_step != $step) {
            reset_healer_recovery();
            $healer_recovery_step = $step;
            $healer_recovery_since = time;
        }
        $healer_click_attempts++;
        $healer_retry_at = time + num('creatorCycleCheffeniaHealerRetryDelay', 3, 0.5);
    }
    info("Clique enviado a Curandeira em $map ($x,$y), personagem " . npc_position_text() .
         '; sem movimentacao. Aguardando resposta/efeitos do servidor.')
         if cheffenia_mode() || flag('creatorCycleDebug', 0);
    transition('HEALER_CLICK_WAIT', num('creatorCycleHealerClickDelay', 1.2, 0));
    return 1;
}
sub advance_step {
    my ($extra_delay) = @_;
    reset_healer_recovery();
    $step = 5;
    $attempt = 0;
    my $extra = defined $extra_delay ? $extra_delay : 0;
    my $general = num('creatorCycleStepDelay', 0.7, 0);
    transition('STEP_START', $general + $extra);
}
sub npc_complete {
    return 0 if !$npc_task;
    my $done = eval { $npc_task->getStatus() == Task::DONE };
    return 0 if !$done;
    my $err = eval { $npc_task->getError() };
    if ($err) {
        my $msg = ref($err) eq 'HASH' ? ($err->{message} || 'Erro no dialogo') : "$err";
        $npc_task = undef;
        retry_or_fail("Falha no NPC: $msg", 0);
        return -1;
    }
    $npc_task = undef;
    return 1;
}
# Aproxima-se do NPC antes de iniciar o dialogo. No OpenKore, Task::TalkNPC
# procura o alvo nas listas de atores visiveis; ele pode nao estar carregado
# se o personagem nasceu longe. O argumento targetNpcPos evita tentar pisar
# exatamente no bloco ocupado pelo NPC.
sub near_npc {
    my ($x, $y) = @_;
    return 0 if !$char;
    my $pos = $char->{pos};
    return 0 if !$pos || !defined $pos->{x} || !defined $pos->{y};
    return (abs($pos->{x} - $x) <= 3 && abs($pos->{y} - $y) <= 3) ? 1 : 0;
}
sub approach_npc_if_needed {
    my ($which) = @_;
    my ($map, $x, $y) = npc_spec($which);
    return 0 if !defined $map;
    return 0 if current_map() ne $map;
    if (cheffenia_click_visible()) {
        my $npc = find_visible_npc($which);
        if ($npc) {
            my $name = $npc->{name} || $which;
            info("NPC visivel: $name ($x,$y), personagem " . npc_position_text() .
                 '; pulando ai_route e tentando interacao direta.');
            return 0;
        }
        if (cheffenia_visible_only()) {
            # Ao voltar por @go, o personagem ja esta na cidade, mas o
            # servidor ainda pode nao ter enviado os atores locais.
            return wait_for_visible_npc($which);
        }
    }
    return 0 if near_npc($x, $y);
    AI::clear('route');
    ai_route($map, $x, $y, targetNpcPos => 1);
    $deadline = time + num('creatorCycleRouteTimeout', 45, 10);
    #info("Aproximando do $which em $map ($x,$y)...");
    transition('ROUTE_NPC', 0);
    return 1;
}
sub entered_farm {
    my $farm = farm_map();
    return 0 unless current_map() eq $farm;
    $entry_retries = 0;
    $awaiting_visible_npc = '';
    if ($entry_sent_payment) {
        my $before = $entry_payment_zeny_before;
        my $after = $char && $char->{zeny};
        if (defined($before) && defined($after) && $before - $after == cheffenia_config_price()) {
            info('Cheffenia: entrada confirmada e saldo diminuiu pelo valor esperado de ' . cheffenia_config_price() . ' Zeny.');
        } else {
            info('Cheffenia: entrada confirmada; confira o saldo para validar o debito do pagamento.');
        }
    }
    reset_entry_dialog();
    # A troca de mapa pode cancelar a tarefa NPC sem indicar erro.
    clear_npc();
    $failures = 0;
    $attempt = 0;
    my $missing = missing_buffs('entry') || missing_buffs('return');
    if ($missing) {
        return_for_buffs($missing);
        return 1;
    }
    transition('FARM', 0);
    if (hard_mode()) {
        hard_reset();
        $hard_ready_at = time + num('creatorCycleHardLoadDelay', 0.25, 0);
        AI::state(AI::MANUAL());
        info('Hard: controlador de combate a distancia ativo.');
    } else {
        AI::state(AI::AUTO());
    }
    info("Entrou em $farm; IA liberada para teleportar e combater.")
        if flag('creatorCycleDebug', 0);
    return 1;
}
sub on_self_died {
    return unless flag('creatorCycle', 0);
    return if $state eq 'WAIT_REVIVE';
    $entry_retries = 0;
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    reset_entry_dialog();
    clear_npc();

    quiet_ai();

    #info('Personagem morreu: aguardando retorno ao ponto de renascimento.');
    $respawn_at = time + num('creatorCycleRespawnDelay', 3, 0);
    transition('WAIT_REVIVE', 0);
}
# O pacote 'packet_skilluse' representa habilidade aplicada/confirmada
# pelo servidor (nao apenas solicitada). Nao depende de monster morrer.
# Check only the configured catalyst; zero disables this check.
sub supply_problem {
    my $id = num('creatorCycleCatalystID', 7136, 0);
    my $min = num('creatorCycleCatalystMin', 1, 0);
    return '' unless $id && $min;
    my $inv = eval { $char->inventory() };
    return '' unless $inv && eval { $inv->isReady() };
    my $item = eval { $inv->getByNameID($id) };
    return '' if $@;
    my $qty = $item ? ($item->{amount} || 0) : 0;
    return $qty < $min ? "Catalisador ID $id insuficiente ($qty/$min); reabasteca manualmente" : '';
}

sub tick {
    my $enabled = flag('creatorCycle', 0);
    if (!$enabled) {
        if ($enabled_before) {
            clear_npc();

            $cheffenia_before = '';
            transition('IDLE', 0);
            #info('Desativado pelo config.txt. AI mantida no estado atual.');
        }
        $enabled_before = 0;
        return;
    }
    # Aguardar o login completo para validar configs e iniciar o primeiro ciclo.
    # Assim nao pausamos a preparacao durante a carga parcial do config.txt.
    return if !$char || !$net || $net->getState() != Network::IN_GAME;
    return if AI::state() == AI::OFF();
    if (!$enabled_before) {
        $entry_retries = 0;
        $enabled_before = 1;
        $cheffenia_before = farm_map();
        $failures = 0;
        #info('Login confirmado; verificando configuracao e iniciando ciclo.');
        return stop_with_error('Configuracao incompleta') unless check_config();
        restart_city('Inicio do plugin', 0);
        info('Modo selecionado: ' . (cheffenia_mode() ? 'Cheffenia/Prontera' : 'Padrao/Jawaii'));
    }
    # Trocar modo com o plugin ativo reinicia o ciclo na cidade correta.
    if (farm_map() ne $cheffenia_before) {
        $entry_retries = 0;
        $cheffenia_before = farm_map();
        $failures = 0;
        return stop_with_error('Configuracao incompleta para o novo modo') unless check_config();
        restart_city('Modo alterado', 0);
        info('Modo alterado: ' . (cheffenia_mode() ? 'Cheffenia/Prontera' : 'Padrao/Jawaii'));
    }
    if ($char->{dead}) {
        on_self_died() if $state ne 'WAIT_REVIVE';
        if ($state eq 'WAIT_REVIVE' && flag('creatorCycleAutoRespawn', 1)
            && time >= $respawn_at) {
            Commands::run('respawn');
            #info('Solicitando respawn.');
            $respawn_at = time + num('creatorCycleRespawnRetry', 10, 3);
        }
        return;
    }
    if ($state eq 'WAIT_REVIVE') {
        restart_city('Personagem ressuscitou', num('creatorCycleReturnDelay', 1, 0));
        return;
    }
    if ($state eq 'FARM' && current_map() ne farm_map()) {
        hard_reset();
        restart_city('Saiu da Cheffenia', 0);
        return;
    }
    if ($state eq 'FARM') {
        my $missing = missing_buffs('return');
        return return_for_buffs($missing) if $missing;
        my $lack = supply_problem();
        if ($lack) { hard_cancel_attack(); return stop_with_error($lack); }
        my $hp = num('creatorCycleReturnHPPercent', 70, 0);
        my $sp = num('creatorCycleReturnSPPercent', 10, 0);
        if (($hp && $char->{hp_max} && defined $char->{hp} && $char->{hp} * 100 < $char->{hp_max} * $hp)
            || ($sp && $char->{sp_max} && defined $char->{sp} && $char->{sp} * 100 < $char->{sp_max} * $sp)) {
            hard_cancel_attack(); return restart_city('HP/SP abaixo do limite', 0);
        }
        return;
    }
    return if $state eq 'HALTED';
    if ($state eq 'ENTRY_RETRY_WAIT') {
        return entered_farm() if current_map() eq farm_map();
        return stop_with_error('Saiu de Prontera durante espera para repetir dialogo')
            if current_map() ne city_map();
        return if AI::state() == AI::OFF() || time < $next_at;
        return stop_with_error('Outro dialogo ativo; nao repetirei entrada automaticamente.')
            if defined($talk{ID}) && length($talk{ID});
        $step = 5;
        transition('STEP_START', 0);
        return;
    }

    # A congelacao pode persistir apos @go prontera. Esperar o proprio
    # status do servidor desaparecer antes de interagir com NPCs ou usar skill.
    if (cheffenia_mode() && current_map() eq city_map()
        && $state =~ /\A(?:STEP_START|WAIT_NPC_VISIBLE|HEALER_CLICK_WAIT|NPC_WAIT|ROUTE_NPC|WAIT_BUFFS)\z/) {
        my $blocked = incapacitating_status();
        if ($blocked) {
            enter_status_recovery($blocked);
            return;
        }
    }
    return if time < $next_at;

    if ($state eq 'WAIT_BUFFS') {
        if (current_map() ne city_map()) {
            return restart_city('Saiu da cidade enquanto aguardava buffs', 0);
        }
        my $missing = missing_buffs('entry');
        if (!$missing) {
            info('Buffs obrigatorios confirmados; retomando entrada na Cheffenia.');
            transition('STEP_START', 0);
        } elsif ($buff_wait_deadline && time >= $buff_wait_deadline) {
            stop_with_error('Tempo de espera dos buffs expirou: ' . $missing);
        } else {
            transition('WAIT_BUFFS', num('creatorCycleBuffPollInterval', 0.25, 0.1));
        }
        return;
    }
    if ($state eq 'WAIT_STATUS_RECOVERY') {
        if (current_map() ne city_map()) {
            restart_city('Saiu da cidade durante a recuperacao', 1);
            return;
        }
        my $blocked = incapacitating_status();
        if (!$blocked) {
            info('Incapacitacao terminou; reiniciando preparo pelo healer.');
            $status_recovery_deadline = 0;
            $step = 0;
            transition('STEP_START', num('creatorCycleCheffeniaAfterStatusDelay', 0.7, 0));
        } elsif (time >= $status_recovery_deadline) {
            stop_with_error("Status '$blocked' permaneceu por tempo excessivo; nao enviei habilidade durante o bloqueio.");
        } else {
            transition('WAIT_STATUS_RECOVERY', num('creatorCycleCheffeniaStatusPollInterval', 0.5, 0.1));
        }
        return;
    }

    if ($state eq 'GO_SEND') {
        # Pode ja ter chegado a cidade entre duas iteracoes.
        if (current_map() eq city_map()) {

            $step = 0;
            $attempt = 0;
            transition('STEP_START', num('creatorCycleStepDelay', 0.7, 0));
            return;
        }
        quiet_ai();
        if (++$go_attempt > num('creatorCycleGoRetries', 3, 1)) {
            stop_with_error('Nao foi possivel chegar a cidade pelo comando @go');
            return;
        }
        send_go();
        $deadline = time + num('creatorCycleGoTimeout', 15, 3);
        transition('GO_WAIT', num('creatorCycleGoDelay', 2, 0));
    }
    elsif ($state eq 'GO_WAIT') {
        if (current_map() eq city_map()) {

            $step = 0;
            $attempt = 0;
            transition('STEP_START', num('creatorCycleStepDelay', 0.7, 0));
        } elsif (time >= $deadline) {
            transition('GO_SEND', num('creatorCycleRetryDelay', 3, 0));
        }
    }
    elsif ($state eq 'WAIT_NPC_VISIBLE') {
        # Sem movimento e sem reiniciar o preparo enquanto o NPC nao foi
        # carregado. Assim evita corridas de carregamento apos @go prontera.
        if (current_map() ne city_map()) {
            $awaiting_visible_npc = '';
            retry_or_fail('Saiu da cidade enquanto aguardava NPCs', 1);
            return;
        }
        my $which = $awaiting_visible_npc;
        unless ($which eq 'healer' || $which eq 'teleporter') {
            stop_with_error('Estado de espera de NPC invalido');
            return;
        }
        my $npc = find_visible_npc($which);
        if ($npc) {
            my ($map, $x, $y) = npc_spec($which);
            info("NPC $which carregado em $map ($x,$y); retomando etapa $step.")
                if flag('creatorCycleDebug', 0);
            $awaiting_visible_npc = '';
            transition('STEP_START', 0);
            return;
        }
        if (time >= $deadline) {
            my ($map, $x, $y) = npc_spec($which);
            $awaiting_visible_npc = '';
            retry_or_fail("NPC $which em $map ($x,$y) nao apareceu em " .
                num('creatorCycleCheffeniaNpcLoadTimeout', 12, 1) .
                ' s; personagem ' . npc_position_text(), 0);
            return;
        }
        # Polling leve; deadline original mantida, nao reiniciada.
        transition('WAIT_NPC_VISIBLE', num('creatorCycleCheffeniaNpcLoadPollInterval', 0.25, 0.1));
    }
    elsif ($state eq 'STEP_START') {
        if (current_map() ne city_map()) {
            retry_or_fail('Saiu da cidade durante a preparacao', 1);
            return;
        }
        if ($step == 0 || $step == 4) {
            if (healer_direct()) {
                # NPCs de Prontera podem estar longe do ponto de @go.
                # Aproxima antes do clique direto, mas nao altera Jawaii.
                return if cheffenia_mode() && approach_npc_if_needed('healer');
                direct_healer_click();
                return;
            }
            return if approach_npc_if_needed('healer');
            return unless start_npc('healer');
            transition('NPC_WAIT', 0);
        }
        elsif ($step == 5) {
            # O NPC ja estava na lista de atores no ponto de chegada de @go.
            # Tentar conversar direto evita a mesma falha de rota do healer.
            # Cheffenia sempre valida a presenca do NPC antes de iniciar
            # dialogo, mesmo se EntryDirect estiver habilitado.
            if (cheffenia_click_visible() || !teleporter_direct()) {
                return if approach_npc_if_needed('teleporter');
            }
            my $missing = missing_buffs('entry');
            return begin_buff_wait($missing) if $missing;
            if (cheffenia_mode() && flag('creatorCycleCheffeniaSmartEntry', 1)) {
                my $lack = supply_problem();
                return stop_with_error($lack) if $lack;
                start_cheffenia_dialog();
                return;
            }
            return unless start_npc('teleporter');
            #info('Teleportador: interacao enviada sem rota.')
                #if flag('creatorCycleTeleporterDirect', 1);
            $deadline = time + (cheffenia_mode()
                ? num('creatorCycleCheffeniaEntryTimeout', 35, 5)
                : num('creatorCycleTeleportTimeout', 35, 5));
            transition('TELEPORT_WAIT', 0);
        }
    }
    elsif ($state eq 'CHEFFENIA_DIALOG') {
        check_cheffenia_dialog();
    }
    elsif ($state eq 'HEALER_CLICK_WAIT') {
        if (!cheffenia_mode()) {
            # Comportamento original de Jawaii preservado.
            advance_step();
            return;
        }
        if (healer_sp_ready()) {
            my $sp = $char->{sp};
            info("Healer confirmado por SP: $sp (minimo " . healer_sp_threshold() . ").")
                if flag('creatorCycleDebug', 0);
            advance_step();
            return;
        }
        my $spent = time - $healer_recovery_since;
        my $max_wait = num('creatorCycleCheffeniaHealerRecoveryTimeout', 30, 5);
        my $max_clicks = num('creatorCycleCheffeniaHealerMaxClicks', 5, 1);
        my $sp = defined($char->{sp}) ? $char->{sp} : '?';
        if ($spent >= $max_wait || ($healer_click_attempts >= $max_clicks && time >= $healer_retry_at)) {
            stop_with_error("Healer nao recuperou SP apos $healer_click_attempts clique(s), SP=$sp (esperado " .
                healer_sp_threshold() . "). Confira status, alcance e resposta do NPC.");
        } elsif (time >= $healer_retry_at) {
            info("Healer ainda sem SP suficiente ($sp/" . healer_sp_threshold() .
                 "); tentando novo clique (" . ($healer_click_attempts + 1) . "/$max_clicks).")
                if flag('creatorCycleDebug', 0);
            transition('STEP_START', 0);
        } else {
            transition('HEALER_CLICK_WAIT', num('creatorCycleCheffeniaHealerPollInterval', 0.3, 0.1));
        }
    }
    elsif ($state eq 'ROUTE_NPC') {
        my $which = $step == 5 ? 'teleporter' : 'healer';
        my ($map, $x, $y) = npc_spec($which);
        if (!defined $map || current_map() ne $map) {
            retry_or_fail('Mudanca de mapa durante aproximacao do NPC', 1);
        } elsif (near_npc($x, $y)) {
            AI::clear('route');
            #info("Aproximou-se do $which; iniciando interacao.");
            transition('STEP_START', 0);
        } elsif (time >= $deadline) {
            AI::clear('route');
            retry_or_fail("Nao conseguiu chegar ao $which nas coordenadas $x,$y", 1);
        }
    }
    elsif ($state eq 'NPC_WAIT') {
        # Healer do usuario nao abre dialogo: basta o clique.
        # Task::TalkNPC da o clique no passo 'x' e o remove de steps.
        if (($step == 0 || $step == 4)
            && healer_click_only()
            && $npc_task && $npc_task->{target}
            && defined $npc_task->{stage} && $npc_task->{stage} == 1
            && ref($npc_task->{steps}) eq 'ARRAY' && !@{$npc_task->{steps}}
            && defined $npc_task->{time}
            && time >= $npc_task->{time} + num('creatorCycleHealerClickDelay', 1.2, 0)) {
            #info('Clique no healer enviado; continuando preparo.');
            clear_npc();
            advance_step();
            return;
        }
        my $result = npc_complete();
        return if $result < 0;
        if ($result == 1) {
            advance_step();
        } elsif (time >= $deadline) {
            retry_or_fail('Timeout ao conversar com healer', 0);
        }
    }
    elsif ($state eq 'TELEPORT_WAIT') {
        return if entered_farm();
        if (cheffenia_mode() && $npc_task &&
            eval { $npc_task->getStatus() == Task::DONE }) {
            my $err = eval { $npc_task->getError() };
            if ($err) {
                my $msg = ref($err) eq 'HASH' ? ($err->{message} || 'erro no dialogo') : "$err";
                stop_with_error("NPC de Cheffenia recusou/falhou: $msg. Nenhum pagamento sera tentado novamente.");
                return;
            }
        }
        if (time >= $deadline) {
            if (cheffenia_mode()) {
                # Sem conhecer os dialogos de acesso, NAO repetir nem pagar.
                stop_with_error('Cheffenia: NPC nao levou para ' . farm_map() .
                    '. Verifique a sequencia e se o acesso de 2h esta ativo. ' .
                    'Verifique o menu; nao sera repetido pagamento automaticamente.');
            } else {
                retry_or_fail('Teleporter nao enviou para o mapa esperado', 1);
            }
        }
    }
}

# ------------------ Hard combat v10.7 ------------------
sub hard_mode { return cheffenia_mode() && farm_map() eq 'bossnia_02'; }
sub hard_reset {
    undef $hard_target;
    $hard_target_since = 0;
    $hard_wait_map = 0;
    $hard_ready_at = 0;
    $hard_tp_attempts = 0;
    $hard_last_scan = 0;
    $hard_queue_busy_since = 0;
}
sub hard_active {
    return flag('creatorCycle', 0) && hard_mode() && $state eq 'FARM'
        && $char && !$char->{dead} && $net && $net->getState() == Network::IN_GAME
        && current_map() eq farm_map();
}
sub hard_ids {
    my ($key, $default) = @_;
    return map { $_ => 1 } grep { /^\d+$/ } split /[\s,]+/, cfg($key, $default);
}
# Entrada: [ID da entidade, especie, distancia, nome, posicao estimada].
# Distancias inclusivas em celulas (blockDistance do OpenKore).
sub hard_valid_pos {
    my ($p) = @_;
    return $p && defined($p->{x}) && defined($p->{y});
}
# Corredor conservador de TODAS as aproximacoes geometricas mais curtas
# ate o alcance da habilidade, incluindo o ponto atual.
# Nao e uma rota do mapa: obstaculos podem exigir desvios mais longos.
sub hard_approach_min {
    my ($from, $to, $danger, $range) = @_;
    return 0 unless hard_valid_pos($from) && hard_valid_pos($to) && hard_valid_pos($danger);
    my $total = blockDistance($from, $to);
    my $steps = $total > $range ? $total - $range : 0;
    my $min = blockDistance($from, $danger);
    # A celula atual tambem conta: se ja estiver colado ao perigo, nao conjurar.
    my $here = blockDistance($from, $danger);
    $min = $here if $here < $min;
    # Intersecao dos quadrados de alcance: cada celula que pode ser visitada
    # em k passos e ainda permite chegar a alcance de ataque no prazo minimo.
    for my $k (1 .. $steps) {
        my $remain = $total - $k;
        my $lx = $from->{x} - $k > $to->{x} - $remain ? $from->{x} - $k : $to->{x} - $remain;
        my $hx = $from->{x} + $k < $to->{x} + $remain ? $from->{x} + $k : $to->{x} + $remain;
        my $ly = $from->{y} - $k > $to->{y} - $remain ? $from->{y} - $k : $to->{y} - $remain;
        my $hy = $from->{y} + $k < $to->{y} + $remain ? $from->{y} + $k : $to->{y} + $remain;
        next if $lx > $hx || $ly > $hy;
        # Distancia ao ponto do corredor mais proximo do perigo.
        my $x = $danger->{x} < $lx ? $lx : $danger->{x} > $hx ? $hx : $danger->{x};
        my $y = $danger->{y} < $ly ? $ly : $danger->{y} > $hy ? $hy : $danger->{y};
        my $d = blockDistance({x=>$x, y=>$y}, $danger);
        $min = $d if $d < $min;
    }
    return $min;
}
sub hard_decision {
    my ($rows, $targets, $long, $near, $from, $near_now, $near_path, $long_now, $long_path, $range, $casting_id) = @_;
    my @order = sort { $a->[2] <=> $b->[2] || $a->[1] <=> $b->[1] || $a->[0] cmp $b->[0] } @$rows;
    my ($target) = grep { $targets->{$_->[1]} } @order;
    # Durante Terror Acido ja enfileirado, verificar o alvo REAL e nao outro mais perto.
    if (defined $casting_id) {
        ($target) = grep { $targets->{$_->[1]} && $_->[0] eq $casting_id } @order;
    }
    my @danger = grep { $long->{$_->[1]} || $near->{$_->[1]} } @order;
    # Primeiro todos os perigos de fuga absoluta (mesmo com alvo a 0 celulas).
    for my $d (@danger) {
        return ('escape', $d, "fuga imediata: $d->[2] <= $long_now")
            if $long->{$d->[1]} && $d->[2] <= $long_now;
    }
    for my $d (@danger) {
        next unless $near->{$d->[1]} && $d->[2] <= $near_now;
        return ('escape', $d, "perigo a $d->[2], alvo nao estritamente mais proximo")
            if !$target || $target->[2] >= $d->[2];
    }
    return ('search', undef, 'nenhum alvo permitido visivel') unless $target;
    # Checar TODOS os perigos, inclusive os que hoje estao fora do raio imediato.
    for my $d (@danger) {
        my $limit = $long->{$d->[1]} ? $long_path : $near_path;
        my $min = hard_approach_min($from, $target->[4], $d->[4], $range);
        if ($min <= $limit) {
            my $between = hard_valid_pos($target->[4]) && hard_valid_pos($d->[4])
                ? blockDistance($target->[4], $d->[4]) : 'indefinida';
            return ('escape', $d, "aproximacao insegura: alvo $target->[3] a $target->[2]; distancia entre MVPs $between; minima prevista $min <= $limit");
        }
    }
    return ('attack', $target, 'aproximacao liberada');
}
sub hard_rows {
    my ($targets, $long, $near, $pos) = @_;
    my $list = $monstersList->getItems();
    die 'Lista de monstros/posicao indisponivel' unless ref($list) eq 'ARRAY' && hard_valid_pos($pos);
    my @rows;
    for my $mob (@$list) {
        next unless $mob && defined($mob->{ID}) && defined($mob->{nameID}) && !$mob->{dead};
        my $species = $mob->{nameID};
        next unless $targets->{$species} || $long->{$species} || $near->{$species};
        my $mp = eval { calcPosition($mob) };
        # Perigo sem coordenadas: fuga conservadora. Alvo sem coordenadas: ignorar.
        $mp = undef unless hard_valid_pos($mp);
        next if !$mp && $targets->{$species};
        my $dist = $mp ? blockDistance($pos, $mp) : 0;
        push @rows, [$mob->{ID}, $species, $dist, ($mob->{name} || $species), $mp];
    }
    return \@rows;
}
sub hard_cancel_attack {
    # Limpar a fila antes de teleportar; nao enviar nova skill ao alvo anterior.
    $char->sendAttackStop() if AI::inQueue('attack');
    AI::clear('attack', 'route', 'move', 'skill_use', 'items_take', 'take', 'items_gather');
    undef $hard_target;
    $hard_target_since = 0;
}
sub hard_map_changed {
    # O hook nativo tambem ocorre em teleporte no mesmo mapa.
    return unless flag('creatorCycle', 0) && hard_mode() && $state eq 'FARM';
    hard_reset();
    $hard_ready_at = time + num('creatorCycleHardLoadDelay', 0.25, 0);
}
sub hard_teleport {
    my ($reason) = @_;
    hard_cancel_attack();
    # O receiver pode anunciar o mapa antes de a tarefa anterior sair da fila.
    # Nao contabilizar um pedido que o OpenKore ainda nao pode aceitar.
    if (AI::inQueue('NPC', 'teleport')) {
        if (!$hard_queue_busy_since) {
            $hard_queue_busy_since = time;
            info('Hard: fila ocupada; aguardando liberar antes de solicitar fuga.') if flag('creatorCycleHardDebug', 1);
        }
        if (time - $hard_queue_busy_since >= num('creatorCycleHardQueueTimeout', 0.8, 0.1)) {
            AI::clear('teleport');
            return restart_city('Fila de teleporte/NPC bloqueada', 0);
        }
        return;
    }
    $hard_queue_busy_since = 0;
    if ($hard_tp_attempts >= num('creatorCycleHardTeleportMaxAttempts', 2, 1)) {
        notice('Hard: teleporte sem confirmacao; retornando ao healer em vez de repetir indefinidamente.');
        return restart_city('Falha de teleporte', 0);
    }
    AI::ai_useTeleport(1);
    unless (AI::inQueue('teleport')) {
        notice('Hard: teleporte nao entrou na fila; retornando a cidade.');
        return restart_city('Teleporte recusado', 0);
    }
    ++$hard_tp_attempts;
    $hard_wait_map = time + num('creatorCycleHardTeleportTimeout', 2.5, 0.5);
    info("Hard: TELEPORTE - $reason (tentativa $hard_tp_attempts)") if flag('creatorCycleHardDebug', 1);
}
sub hard_tick {
    return unless hard_active();
    return if AI::state() == AI::OFF();
    my $missing = missing_buffs('return');
    return return_for_buffs($missing) if $missing;
    # Nao permitir que a IA automatica escolha outro MVP.
    AI::state(AI::MANUAL()) if AI::state() != AI::MANUAL();
    my $now = time;
    return if $now < $hard_last_scan + num('creatorCycleHardScanInterval', 0.03, 0);
    $hard_last_scan = $now;
    if ($hard_wait_map) {
        return if $now < $hard_wait_map;
        AI::clear('teleport', 'skill_use');
        return hard_teleport('sem confirmacao do teleporte anterior');
    }
    my %targets = hard_ids('creatorCycleHardTargets', '1733,1734,1647,1648');
    my %long = hard_ids('creatorCycleHardLongEscape', '1779,1751,1832');
    my %near = hard_ids('creatorCycleHardDistanceEscape', '1917,1874,2022');
    die 'Hard: listas vazias ou sobrepostas' if !keys(%targets) || !keys(%long) || !keys(%near)
        || (grep { $long{$_} || $near{$_} } keys %targets) || (grep { $near{$_} } keys %long);
    my $pos = calcPosition($char);
    my $rows = hard_rows(\%targets, \%long, \%near, $pos);
    my $casting = defined($hard_target) && grep({ $_->[0] eq $hard_target } @$rows) ? $hard_target : undef;
    my ($action, $mob, $why) = hard_decision($rows, \%targets, \%long, \%near, $pos,
        num('creatorCycleHardNearImmediate', 5, 1), num('creatorCycleHardNearApproach', 3, 1),
        num('creatorCycleHardLongImmediate', 10, 1), num('creatorCycleHardLongApproach', 6, 1),
        num('creatorCycleSkillRange', 9, 1), $casting);
    # Nao esperar a janela de carga se ja chegou um perigo prioritario.
    return hard_teleport("$mob->[3] ID $mob->[1] a $mob->[2] celulas; $why") if $action eq 'escape';
    return if $now < $hard_ready_at || AI::inQueue('teleport', 'NPC');
    $hard_queue_busy_since = 0;
    my $strip = hard_strip_status();
    if ($strip) {
        hard_cancel_attack();
        return restart_city("Equipamento removido: $strip", 0);
    }
    my $hp = num('creatorCycleReturnHPPercent', 70, 0);
    if ($hp > 0 && $char->{hp_max} && defined($char->{hp}) && $char->{hp} * 100 < $char->{hp_max} * $hp) {
        hard_cancel_attack();
        return restart_city("HP abaixo de $hp%", 0);
    }
    # Nao trocar um Terror Acido ja enfileirado por outro alvo; fuga continua acima.
    return if AI::inQueue('skill_use') && defined($hard_target);
    if ($action eq 'search') { return hard_teleport('nenhum alvo permitido visivel'); }
    if (defined($hard_target) && $hard_target eq $mob->[0]) {
        my $range = num('creatorCycleSkillRange', 9, 1);
        $hard_target_since = $now if $mob->[2] <= $range;
        return hard_teleport('alvo perdido/ataque interrompido ou tempo de aproximacao excedido')
            if !AI::inQueue('attack') || ($mob->[2] > $range && $now - $hard_target_since > num('creatorCycleHardAttackTimeout', 8, 1));
        return;
    }
    hard_cancel_attack();
    $hard_target = $mob->[0];
    $hard_target_since = $now;
    info("Hard: ALVO $mob->[3] ID $mob->[1] a $mob->[2] celulas; aproximacao liberada") if flag('creatorCycleHardDebug', 1);
    if (flag('creatorCycleHardDebug', 1)) {
        my @visible;
        for my $actor (@{$monstersList->getItems()}) {
            next unless $actor && defined($actor->{nameID}) && !$actor->{dead};
            my $mp = eval { calcPosition($actor) };
            my $d = hard_valid_pos($mp) ? blockDistance($pos, $mp) : '?';
            push @visible, ($actor->{name} || '?') . " ID $actor->{nameID} d=$d";
        }
        info('Hard: visiveis na selecao: ' . join(' | ', @visible));
    }
    AI::attack($hard_target);
}
sub hard_pre_ai {
    return unless hard_active();
    my $ok = eval { hard_tick(); 1 };
    stop_with_error("Hard: $@") unless $ok;
}

sub on_main_loop {
    my $ok = eval { tick(); 1 };
    stop_with_error("Erro Perl: $@") unless $ok || $state eq 'HALTED';
}
sub on_reload {
    $entry_retries = 0;
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    clear_npc();

    $state = 'IDLE';

    $enabled_before = 0;
    $cheffenia_before = '';
    $failures = 0;
    #info('Recarregado.');
}
sub on_unload {
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    clear_npc();

    Plugins::delHooks($hooks) if $hooks;
    #info('Descarregado.');
}

Plugins::register($PLUGIN, 'CreatorCycle v1.2: Cheffenia access and ranged combat',
                  \&on_unload, \&on_reload);
# Hooks de acesso e combate do Creator.
$hooks = Plugins::addHooks(
    ['mainLoop_pre', \&on_main_loop],
    ['AI_pre/manual', \&hard_pre_ai],
    ['Network::Receive::map_changed', \&hard_map_changed],

    ['self_died', \&on_self_died],
    ['npc_talk_responses', \&on_cheffenia_dialog_event],
    ['packet/npc_talk_continue', \&on_cheffenia_dialog_event],
    ['npc_talk_done', \&on_cheffenia_dialog_event],
);

1;
