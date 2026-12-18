# ChampionCycle - OpenKore (Perl)
# Instale em plugins/ChampionCycle/ChampionCycle.pl
# v10.10: renovacao Hard por Zeny (5kk), menu validado e bloqueio de cobranca repetida.
# v10.9: valida Azura em IA manual, evita teleporte recusado e registra retornos.
# v10.8: reconhece novo menu e acesso rapido da dificuldade configurada.
# v10.7: Hard com fuga preventiva por geometria e todos os perigos visiveis.
# v10.6: Modo Hard com selecao exclusiva de alvo e fuga por distancia.
# v10.5: Corrige retorno congelado apos Azura e verifica recuperacao de SP no healer.
# Inclui espera por status incapacitantes e reduz spam de Zen; mantem pagamento 2kk da v10.4.
# Cheffenia: NPC de entrada, healer e retorno apos Azura configuraveis.
# Facil/Hard: nunca usa Passe; pagamento em Zeny uma vez por periodo na sessao.
# Mantem suporte a Monk e atrasos/confirmacoes da v9.1.
# Requer os modulos que acompanham o OpenKore oficial.
package ChampionCycle;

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

my $PLUGIN = 'ChampionCycle';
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
my $cheffenia_before = -1;
my $respawn_at = 0;
my $last_kill_at = 0;
my $fast_return = 0;  # Retorno rapido apos espera configuravel do Azura
# Preparo baseado em estados do servidor. Apos a confirmacao,
# delays opcionais do config.txt controlam a proxima etapa.
my $pending_skill_id = 0;
my $pending_skill_level = 0;
my $pending_skill_name = '';
my $pending_skill_ack = 0;
my $pending_skill_tries = 0;
my $pending_skill_retry_at = 0;
my $pending_skill_deadline = 0;
# Para Monk: quantidade de esferas ANTES de cada envio.
# So inicia uma nova invocacao depois de confirmar aumento no servidor.
my $pending_spheres_before;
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
# v10.5: recuperacao segura depois do Azura em Cheffenia.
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
my $hard_missing_prep_since = 0;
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
    $state = $to;
    $next_at = time + ($wait || 0);
    #info("Estado => $state") if flag('championCycleDebug', 0);
}
# A selecao de modo so altera NPCs, mapa de farm e comando de retorno.
# Todas as etapas de Zen/Furia/Zen, hooks e delays sao compartilhadas.
sub cheffenia_mode { return flag('championCycleCheffenia', 0); }
sub npc_location_key {
    my ($which) = @_;
    return cheffenia_mode()
        ? ($which eq 'healer' ? 'championCycleCheffeniaHealer'
                                 : 'championCycleCheffeniaEntryNpc')
        : ($which eq 'healer' ? 'championCycleHealer'
                                 : 'championCycleTeleporter');
}
sub npc_sequence_key {
    my ($which) = @_;
    return cheffenia_mode()
        ? ($which eq 'healer' ? 'championCycleCheffeniaHealerSequence'
                                 : 'championCycleCheffeniaEntrySequence')
        : ($which eq 'healer' ? 'championCycleHealerSequence'
                                 : 'championCycleTeleporterSequence');
}
sub healer_direct {
    return cheffenia_mode()
        ? flag('championCycleCheffeniaHealerDirect', 1)
        : flag('championCycleHealerDirect', 1);
}
# Em Prontera, NPC visivel na lista de atores pode ser clicado sem rota.
# Este modo evita usar o campo de navegacao para tentar chegar ate o NPC.
# Visibilidade nao garante que o servidor aceite a interacao a distancia.
sub cheffenia_click_visible { return cheffenia_mode() && flag('championCycleCheffeniaClickVisible', 1); }
sub cheffenia_visible_only { return cheffenia_click_visible() && flag('championCycleCheffeniaVisibleOnly', 1); }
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
    my $timeout = num('championCycleCheffeniaEntryTimeout', 40, 5);
    $deadline = time + $timeout;
    transition('CHEFFENIA_DIALOG', 0);
    my $ok = eval { $npc->sendTalk(); 1 };
    if (!$ok) {
        stop_with_error("Falha ao conversar com Guardiao da Cheffenia: $@");
        return 0;
    }
    info('Guardiao: verificando acesso da Cheffenia (' . farm_map() . ').')
        if flag('championCycleDebug', 0);
    return 1;
}

# Eventos do NPC; as respostas vem de Globals::talk{responses}, ja
# processadas pelo receiver do OpenKore. A acao so e enviada no mainLoop.
sub on_cheffenia_dialog_event {
    my ($hook, $args) = @_;
    return unless flag('championCycle', 0) && cheffenia_mode();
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
    info("Cheffenia: $why (opcao $choice).") if flag('championCycleDebug', 0);
}
sub cheffenia_expected_price { return hard_mode() ? 5000000 : 2000000; }
sub cheffenia_config_price { return num('championCycleCheffeniaPriceZeny', cheffenia_expected_price(), 1); }
sub check_zeny_cost {
    my ($label) = @_;
    my $price = cheffenia_config_price();
    return 0 if hard_mode() && $price != cheffenia_expected_price();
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
    if (defined($quick) && flag('championCycleCheffeniaQuickEntry', 1)) {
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
    my $area = num('championCycleCheffeniaEntryArea', 0, 0);
    if ($area > 3) { return stop_with_error('championCycleCheffeniaEntryArea aceita apenas 0 a 3'); }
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
        return stop_with_error('Hard: pagamento recusado; modo Dificil nao foi selecionado neste dialogo.')
            if hard_mode() && $entry_selected_mode ne 'bossnia_02';
        unless (flag('championCycleCheffeniaAutoPayZeny', 0)) {
            return stop_with_error('Acesso vencido. Ative championCycleCheffeniaAutoPayZeny 1 para pagar com Zeny.');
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
        $payment_guard_until{$mode} = time + (hard_mode() ? 7200 : num('championCycleCheffeniaPassDurationSeconds', 7200, 60));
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
sub check_cheffenia_dialog {
    return entered_farm() if current_map() eq farm_map();
    return stop_with_error('Saiu de Prontera durante o dialogo sem entrar na Cheffenia')
        if current_map() ne city_map();
    if (time >= $deadline) {
        return stop_with_error('Timeout do dialogo da Cheffenia: acesso/pagamento nao confirmado; sem repeticao automatica.');
    }
    return if !$entry_event;
    return if time < $entry_event_at + num('championCycleCheffeniaTalkDelay', 0.45, 0);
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
    my $timeout = num('championCycleCheffeniaNpcLoadTimeout', 12, 1);
    $deadline = time + $timeout;
    AI::clear('route');
    info("NPC $which em ($x,$y) ainda nao apareceu apos troca de mapa; aguardando ate $timeout s (sem rota).")
        if flag('championCycleDebug', 0);
    transition('WAIT_NPC_VISIBLE', 0);
    return 1;
}

sub healer_click_only {
    return cheffenia_mode()
        ? flag('championCycleCheffeniaHealerClickOnly', 1)
        : flag('championCycleHealerClickOnly', 1);
}
sub teleporter_direct {
    return cheffenia_mode()
        ? flag('championCycleCheffeniaEntryDirect', 0)
        : flag('championCycleTeleporterDirect', 1);
}
sub go_command {
    return cheffenia_mode()
        ? cfg('championCycleCheffeniaGoCommand', '@go prontera')
        : cfg('championCycleGoCommand', '@go jawaii');
}
sub farm_map {
    # No modo Cheffenia, o mapa precisa coincidir com lockMap nativo.
    # No fluxo padrao permanece a configuracao original do usuario.
    return lc cfg('championCycleCheffeniaMap', 'bossnia_01') if cheffenia_mode();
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
    if (cfg('lockMap', '') eq '') {
        notice('Configure lockMap nativo do OpenKore antes de ativar.');
        return 0;
    }
    if (cheffenia_mode() && lc(cfg('lockMap', '')) ne farm_map()) {
        notice('Cheffenia: lockMap deve ser igual a championCycleCheffeniaMap (' . farm_map() . ').');
        return 0;
    }
    if (hard_mode()) {
        if (!flag('championCycleCheffeniaSmartEntry', 1) || !flag('championCycleCheffeniaReturnAfterAsura', 1)) {
            notice('Hard exige SmartEntry 1 e ReturnAfterAsura 1.');
            return 0;
        }
        if (flag('championCycleCheffeniaAutoPayZeny', 0) && cheffenia_config_price() != 5000000) {
            notice('Hard: configure championCycleCheffeniaPriceZeny 5000000 para habilitar o pagamento.');
            return 0;
        }
        if (cfg('attackUseWeapon', 1) != 0) {
            notice('Hard exige attackUseWeapon 0 para usar somente Azura.');
            return 0;
        }
        my $asura_ok = 0;
        for (my $i = 0; exists $config{"attackSkillSlot_$i"}; $i++) {
            my $key = "attackSkillSlot_$i";
            next unless cfg($key, '') =~ /^(?:MO_EXTREMITYFIST|271)$/i;
            next if flag("${key}_disabled", 0);
            $asura_ok = 1 if cfg("${key}_manualAI", 0) =~ /^(?:1|2)$/;
        }
        unless ($asura_ok) {
            notice('Hard: configure attackSkillSlot MO_EXTREMITYFIST com manualAI 2 e disabled 0. Sem isso o Azura nao funciona em IA manual.');
            return 0;
        }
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
    if (!cheffenia_mode() && cfg('championCycleCityMap', '') ne '' &&
        lc(cfg('championCycleCityMap', '')) ne $healer_map) {
        notice('championCycleCityMap antigo difere do mapa do healer. Remova ou corrija.');
        return 0;
    }
    for my $which (qw(healer teleporter)) {
        next if $which eq 'teleporter' && cheffenia_mode()
             && flag('championCycleCheffeniaSmartEntry', 1);
        my $key = npc_sequence_key($which);
        my $seq = cfg($key, '');
        if ($seq !~ /\S/ || $seq !~ /\A(?:c|n|x|k|r\d+|w\d+)(?:\s+(?:c|n|x|k|r\d+|w\d+))*\z/i) {
            notice("Sequencia $key invalida; use c, n, x, r0, r1, w1 etc.");
            return 0;
        }
    }
    my $sphere_mode = lc cfg('championCycleSphereMode', 'zen');
    if ($sphere_mode ne 'zen' && $sphere_mode ne 'monk') {
        notice('championCycleSphereMode deve ser zen (Champion) ou monk (Monk).');
        return 0;
    }
    if ($sphere_mode eq 'monk') {
        my $sphere_id = cfg('championCycleCallSpiritsSkillID', 261);
        my $sphere_level = cfg('championCycleCallSpiritsLevel', 5);
        if ($sphere_id !~ /^\d+$/ || $sphere_level !~ /^\d+$/ || $sphere_level != 5) {
            notice('Para Monk, configure championCycleCallSpiritsSkillID 261 e championCycleCallSpiritsLevel 5.');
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
    my $percent = num('championCycleCheffeniaHealerMinSPPercent', 80, 0);
    $percent = 100 if $percent > 100;
    my $minimum = num('championCycleCheffeniaHealerMinSP', 100, 1);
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
    clear_pending_skill();
    reset_healer_recovery();
    $step = 0;
    $attempt = 0;
    $status_recovery_name = $reason;
    my $timeout = $reason =~ /strip/i && hard_mode()
        ? num('championCycleHardStripRecoveryTimeout', 220, 10)
        : num('championCycleCheffeniaStatusRecoveryTimeout', 90, 10);
    $status_recovery_deadline = time + $timeout;
    info("Aguardando status '$reason' terminar antes de clicar no healer/usar Zen (ate $timeout s).")
        if flag('championCycleDebug', 0);
    transition('WAIT_STATUS_RECOVERY', 0);
}

sub clear_pending_skill {
    $pending_skill_id = 0;
    $pending_skill_level = 0;
    $pending_skill_name = '';
    $pending_skill_ack = 0;
    $pending_skill_tries = 0;
    $pending_skill_retry_at = 0;
    $pending_skill_deadline = 0;
    $pending_spheres_before = undef;
}
sub clear_npc {
    if ($npc_task) {
        eval { $npc_task->stop() if $npc_task->getStatus() != Task::DONE; };
        $npc_task = undef;
    }
    AI::clear('NPC');
}
sub quiet_ai {
    AI::state(AI::MANUAL());
    AI::clear('attack');
    AI::clear('route');
    AI::clear('items_take');
}
sub stop_with_error {
    my ($why) = @_;
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    notice("PAUSADO: $why");
    clear_npc();
    clear_pending_skill();
    quiet_ai();
    transition('HALTED', 0);
    notice('Corrija a configuracao e mude championCycle de 0 para 1 para reiniciar.');
}
sub restart_city {
    my ($why, $wait) = @_;
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    clear_npc();
    clear_pending_skill();
    quiet_ai();
    $step = 0;
    $attempt = 0;
    $go_attempt = 0;
    $fast_return = 0;
    info("Hard: retorno para cidade - $why") if hard_mode();
    transition('GO_SEND', $wait || 0);
}
sub retry_or_fail {
    my ($why, $restart_in_city) = @_;
    $failures++;
    my $limit = num('championCycleMaxFailures', 5, 1);
    if ($failures >= $limit) {
        stop_with_error("$why (falhou $failures vezes)");
        return;
    }
    notice("$why; falhas acumuladas $failures/$limit");
    if ($restart_in_city) {
        restart_city($why, num('championCycleRetryDelay', 3, 0));
    } else {
        $attempt++;
        if ($attempt > num('championCycleNpcRetries', 2, 0)) {
            restart_city('NPC falhou repetidamente', num('championCycleRetryDelay', 3, 0));
        } else {
            clear_npc();
            transition('STEP_START', num('championCycleRetryDelay', 3, 0));
        }
    }
}
sub send_go {
    my $go = go_command();
    $go =~ s/^\s+|\s+$//g;
    $go = "c $go" unless $go =~ /^c\s+/i;
    Commands::run($go);
    info("Enviado: $go") if flag('championCycleDebug', 0);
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
        if flag('championCycleDebug', 0);
    $deadline = time + num('championCycleNpcTimeout', 30, 3);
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
        $healer_retry_at = time + num('championCycleCheffeniaHealerRetryDelay', 3, 0.5);
    }
    info("Clique enviado a Curandeira em $map ($x,$y), personagem " . npc_position_text() .
         '; sem movimentacao. Aguardando resposta/efeitos do servidor.')
         if cheffenia_mode() || flag('championCycleDebug', 0);
    transition('HEALER_CLICK_WAIT', num('championCycleHealerClickDelay', 1.2, 0));
    return 1;
}
sub cast_skill {
    my ($idkey, $levelkey, $default_id, $default_level, $name) = @_;
    my $id = cfg($idkey, $default_id);
    my $level = cfg($levelkey, $default_level);
    if ($id !~ /^\d+$/ || $level !~ /^\d+$/ || $level < 1) {
        stop_with_error("ID/level incorreto para $name");
        return 0;
    }
    clear_pending_skill();
    $pending_skill_id = 0 + $id;
    $pending_skill_level = 0 + $level;
    $pending_skill_name = $name;
    $pending_skill_tries = 1;
    $pending_skill_retry_at = time + (cheffenia_mode()
        ? num('championCycleCheffeniaSkillRetryInterval', 1.5, 0.5)
        : num('championCycleSkillRetryInterval', 0.25, 0.10));
    $pending_skill_deadline = time + num('championCycleSkillTimeout', 12, 2);
    Commands::run("ss $id $level");
    #info("Usando $name: ss $id $level (sem delay artificial)");
    transition('SKILL_WAIT', 0);
    return 1;
}
# Cada demora especifica soma-se ao delay generico entre etapas,
# para reproduzir os tempos da v5 quando os padroes sao utilizados.
# Todos aceitam 0 para remocao completa das esperas artificiais.
sub skill_post_delay {
    if ($step == 1) {
        # Compatibilidade com configs antigas que usavam ZenDelay unico.
        return num('championCycleZen1Delay', num('championCycleZenDelay', 3, 0), 0);
    }
    if ($step == 2) {
        return num('championCycleFuryDelay', 2, 0);
    }
    if ($step == 3) {
        return num('championCycleZen2Delay', num('championCycleZenDelay', 3, 0), 0);
    }
    return 0;
}
sub advance_step {
    my ($extra_delay) = @_;
    reset_healer_recovery();
    $step++;
    $attempt = 0;
    my $extra = defined $extra_delay ? $extra_delay : 0;
    my $general = num('championCycleStepDelay', 0.7, 0);
    transition('STEP_START', $general + $extra);
}
# No Monk, MO_CALLSPIRITS (261) invoca UMA esfera por uso.
# O nivel 5 permite ate cinco esferas, mas nao cria cinco de uma vez.
# As etapas de esfera sao $step 1 (antes da Furia) e 3 (depois).
sub start_monk_spheres {
    if (!$char) {
        retry_or_fail('Personagem indisponivel para contar esferas', 0);
        return;
    }
    # No login, OpenKore pode deixar spirits indefinido quando ainda nao
    # recebeu o primeiro pacote 01D0 com a contagem de esferas. O Monk
    # comeca com zero apos conectar; nao e necessario esperar por 01D0=0
    # antes da primeira invocacao. As proximas esferas continuam dependendo
    # do aumento real de $char->{spirits} comunicado pelo servidor.
    if (!defined($char->{spirits})) {
        $char->{spirits} = 0;
        info('Contagem inicial de esferas ausente; iniciando em 0/5.')
            if flag('championCycleDebug', 0);
    }
    if ($char->{spirits} !~ /^\d+$/) {
        retry_or_fail('Contagem de esferas invalida', 0);
        return;
    }
    if ($char->{spirits} >= 5) {
        # Se ja tem cinco, nao faz invocacoes desnecessarias.
        advance_step(skill_post_delay());
        return;
    }
    my $skill_id = cfg('championCycleCallSpiritsSkillID', 261);
    my $level = cfg('championCycleCallSpiritsLevel', 5);
    if ($skill_id !~ /^\d+$/ || $level !~ /^\d+$/ || $level != 5) {
        stop_with_error('Invocar Esfera exige ID numerico e nivel 5 no config.txt');
        return;
    }
    clear_pending_skill();
    $pending_skill_id = 0 + $skill_id;
    $pending_skill_level = 0 + $level;
    $pending_skill_name = 'Invocar Esfera Espiritual';
    $pending_skill_tries = 1;
    $pending_spheres_before = 0 + $char->{spirits};
    $pending_skill_deadline = time + num('championCycleSphereConfirmTimeout', 3, 1);
    Commands::run("ss $pending_skill_id $pending_skill_level");
    info('Invocando esfera (' . $pending_spheres_before . '/5).')
        if flag('championCycleDebug', 0);
    transition('SPHERE_WAIT', 0);
}

sub check_monk_spheres {
    my $spirits = $char && defined($char->{spirits}) && $char->{spirits} =~ /^\d+$/
        ? 0 + $char->{spirits} : undef;

    # A confirmacao e a contagem de esferas recebida do servidor, nao apenas
    # packet_skilluse: alguns servidores nao emitem esse hook para buffs.
    if (defined $spirits && $spirits > $pending_spheres_before) {
        info("Esferas confirmadas: $spirits/5") if flag('championCycleDebug', 0);
        clear_pending_skill();
        if ($spirits >= 5) {
            # Os delays antigos de Zen1/Zen2 valem so apos completar 5.
            advance_step(skill_post_delay());
        } else {
            # Mantem o mesmo step: nova invocacao somente apos subida real.
            transition('STEP_START', num('championCycleSphereBetweenDelay', 0.3, 0));
        }
        return;
    }

    return if time < $pending_skill_deadline;
    my $limit = num('championCycleSphereMaxAttempts', 5, 1);
    if ($pending_skill_tries >= $limit) {
        my $shown = defined $spirits ? $spirits : '?';
        clear_pending_skill();
        retry_or_fail("Invocar Esfera nao aumentou a contagem (esferas=$shown)", 0);
        return;
    }
    # Sem aumento de esferas, refaz apenas a tentativa atual, nunca em loop
    # rapido. Isto evita enviar 5 comandos de uma vez e perder casts.
    $pending_skill_tries++;
    $pending_skill_deadline = time + num('championCycleSphereConfirmTimeout', 3, 1);
    Commands::run("ss $pending_skill_id $pending_skill_level");
    info("Reenviando Invocar Esfera (tentativa $pending_skill_tries/$limit).")
        if flag('championCycleDebug', 0);
}
# Confirmacao de self-skill pelo evento de packet real.
sub on_prep_skill_used {
    my ($hook, $args) = @_;
    return unless flag('championCycle', 0) && $state eq 'SKILL_WAIT';
    return unless $pending_skill_id && $char && ref($args) eq 'HASH';
    return unless defined $args->{sourceID} && defined $char->{ID}
               && $args->{sourceID} eq $char->{ID};
    return unless defined $args->{skillID} && $args->{skillID} == $pending_skill_id;
    unless ($pending_skill_ack) {
        $pending_skill_ack = 1;
        #info("Servidor confirmou $pending_skill_name; conferindo esferas antes de continuar.")
        #    if flag('championCycleDebug', 0);
    }
}
# Para Zen nao basta enviar a skill: precisamos das 5 esferas no personagem.
# Para Furia esperamos a confirmacao do cast E as esferas serem consumidas.
# Isto permite passar de etapa na primeira iteracao elegivel do loop.
sub prep_skill_ready {
    return 0 unless $char && $pending_skill_id;
    my $spirits = $char->{spirits};
    if ($step == 1 || $step == 3) {
        return defined($spirits) && $spirits >= 5 ? 1 : 0;
    }
    if ($step == 2) {
        # Alguns servidores nao enviam packet_skilluse para auto-buffs.
        # Aceita como confirmacao alternativa o status de Furia ativo.
        my $fury_active = $char->{statuses} && (
            exists $char->{statuses}{'EFST_EXPLOSIONSPIRITS'} ||
            exists $char->{statuses}{'Explosion Spirits'}
        );
        return ( $pending_skill_ack || $fury_active )
               && defined($spirits) && $spirits == 0 ? 1 : 0;
    }
    return $pending_skill_ack;
}
sub check_prep_skill {
    if (prep_skill_ready()) {
        my $specific_delay = skill_post_delay();
        my $finished_skill = $pending_skill_name;
        #info("$finished_skill pronto (esferas: " . ($char->{spirits} // '?') . ").");
        if (flag('championCycleDebug', 0)) {
            my $step_delay = num('championCycleStepDelay', 0.7, 0);
            #info("Aguardando apos $finished_skill: $specific_delay s + "
             #   . "$step_delay s entre etapas.");
        }
        clear_pending_skill();
        advance_step($specific_delay);
        return;
    }
    if (time >= $pending_skill_deadline) {
        my $s = $char ? ($char->{spirits} // '?') : '?';
        my $name = $pending_skill_name;
        clear_pending_skill();
        retry_or_fail("Skill $name nao confirmou preparacao; esferas=$s", 0);
        return;
    }
    return if $pending_skill_ack; # Ja castou; aguardar apenas status/esferas, sem reenviar.
    if (cheffenia_mode() && $pending_skill_name eq 'Zen'
        && $char && defined($char->{sp}) && $char->{sp} < num('championCycleCheffeniaHealerMinSP', 100, 1)) {
        info('SP insuficiente durante Zen; voltando ao healer antes de tentar novamente.');
        clear_pending_skill();
        reset_healer_recovery();
        $step = 0;
        transition('STEP_START', 0);
        return;
    }
    if (time >= $pending_skill_retry_at) {
        my $limit = cheffenia_mode()
            ? num('championCycleCheffeniaSkillMaxAttempts', 8, 1)
            : num('championCycleSkillMaxAttempts', 40, 1);
        if ($pending_skill_tries >= $limit) {
            my $name = $pending_skill_name;
            clear_pending_skill();
            retry_or_fail("Sem confirmacao de $name apos $limit tentativas", 0);
            return;
        }
        $pending_skill_tries++;
        Commands::run("ss $pending_skill_id $pending_skill_level");
        #info("Tentativa $pending_skill_tries de $pending_skill_name (aguardando pos-cast)")
            #if flag('championCycleDebug', 0) && $pending_skill_tries % 5 == 0;
        $pending_skill_retry_at = time + (cheffenia_mode()
        ? num('championCycleCheffeniaSkillRetryInterval', 1.5, 0.5)
        : num('championCycleSkillRetryInterval', 0.25, 0.10));
    }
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
    $deadline = time + num('championCycleRouteTimeout', 45, 10);
    #info("Aproximando do $which em $map ($x,$y)...");
    transition('ROUTE_NPC', 0);
    return 1;
}
sub entered_farm {
    my $farm = farm_map();
    return 0 unless current_map() eq $farm;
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
    transition('FARM', 0);
    if (hard_mode()) {
        hard_reset();
        $hard_ready_at = time + num('championCycleHardLoadDelay', 0.25, 0);
        AI::state(AI::MANUAL());
        info('Hard: controlador exclusivo de combate ativo.');
    } else {
        AI::state(AI::AUTO());
    }
    info("Entrou em $farm; IA liberada para teleportar e combater.")
        if flag('championCycleDebug', 0);
    return 1;
}
sub on_self_died {
    return unless flag('championCycle', 0);
    return if $state eq 'WAIT_REVIVE';
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    reset_entry_dialog();
    clear_npc();
    clear_pending_skill();
    quiet_ai();
    $fast_return = 0;
    #info('Personagem morreu: aguardando retorno ao ponto de renascimento.');
    $respawn_at = time + num('championCycleRespawnDelay', 3, 0);
    transition('WAIT_REVIVE', 0);
}
# O pacote 'packet_skilluse' representa habilidade aplicada/confirmada
# pelo servidor (nao apenas solicitada). Nao depende de monster morrer.
sub on_asura_used {
    my ($hook, $args) = @_;
    return unless flag('championCycle', 0) && $state eq 'FARM';
    return unless $char && !$char->{dead};
    return unless ref($args) eq 'HASH';
    my $skill_id = cfg('championCycleAsuraSkillID', 271);
    return unless $skill_id =~ /^\d+$/;
    return unless defined $args->{skillID} && $args->{skillID} == $skill_id;
    # ID binario da entidade do proprio personagem; ignorar outros players.
    return unless defined $args->{sourceID} && defined $char->{ID};
    return unless $args->{sourceID} eq $char->{ID};

    # Em Cheffenia, o usuario pode optar por continuar dentro do mapa.
    # Nesse caso a IA permanece responsavel pelo combate/recuperacao.
    return if cheffenia_mode() && !flag('championCycleCheffeniaReturnAfterAsura', 1);

    if (hard_mode()) {
        hard_reset();
        AI::clear('move', 'route', 'attack');
    }
    my $wait = num('championCycleAsuraReturnDelay', 1.0, 0);
    info("Azura confirmado; retorno para " . city_map() . " em $wait s.")
        if flag('championCycleDebug', 0);
    clear_npc();
    clear_pending_skill();
    # Interrompe novas acoes da IA, mas nao cancela pacotes de dano/EXP
    # que o servidor ainda vai enviar. O tempo nao depende do abate.
    quiet_ai();
    $step = 0;
    $attempt = 0;
    $go_attempt = 0;
    $fast_return = 1;
    if ($wait > 0) {
        transition('ASURA_RETURN_WAIT', $wait);
    } else {
        # Compatibilidade: configuracao 0 mantem o retorno imediato da v7.
        send_asura_go();
    }
}
sub send_asura_go {
    $go_attempt = 1;
    send_go();
    $deadline = time + num('championCycleAsuraGoRetryInterval', 1.5, 0.2);
    transition('GO_WAIT', 0);
}

sub on_target_died {
    my ($hook, $args) = @_;
    return unless flag('championCycle', 0) && $state eq 'FARM';
    return unless flag('championCycleReturnOnKill', 0);
    return if $char && $char->{dead};
    return if time - $last_kill_at < 1;
    if (flag('championCycleRequireDamage', 1)) {
        my $monster = $args && ref($args) eq 'HASH' ? $args->{monster} : undef;
        return unless $monster && ($monster->{dmgFromYou} || 0) > 0;
    }
    $last_kill_at = time;
    restart_city('Monstro abatido', num('championCycleReturnDelay', 1, 0));
}
sub tick {
    my $enabled = flag('championCycle', 0);
    if (!$enabled) {
        if ($enabled_before) {
            clear_npc();
            clear_pending_skill();
            $fast_return = 0;
            $cheffenia_before = -1;
            transition('IDLE', 0);
            #info('Desativado pelo config.txt. AI mantida no estado atual.');
        }
        $enabled_before = 0;
        return;
    }
    # Aguardar o login completo para validar configs e iniciar o primeiro ciclo.
    # Assim nao pausamos a preparacao durante a carga parcial do config.txt.
    return if !$char || !$net || $net->getState() != Network::IN_GAME;
    if (!$enabled_before) {
        $enabled_before = 1;
        $cheffenia_before = cheffenia_mode();
        $failures = 0;
        #info('Login confirmado; verificando configuracao e iniciando ciclo.');
        return stop_with_error('Configuracao incompleta') unless check_config();
        restart_city('Inicio do plugin', 0);
        info('Modo selecionado: ' . (cheffenia_mode() ? 'Cheffenia/Prontera' : 'Padrao/Jawaii'));
    }
    # Trocar modo com o plugin ativo reinicia o ciclo na cidade correta.
    if (cheffenia_mode() != $cheffenia_before) {
        $cheffenia_before = cheffenia_mode();
        $failures = 0;
        return stop_with_error('Configuracao incompleta para o novo modo') unless check_config();
        restart_city('Modo alterado', 0);
        info('Modo alterado: ' . (cheffenia_mode() ? 'Cheffenia/Prontera' : 'Padrao/Jawaii'));
    }
    if ($char->{dead}) {
        on_self_died() if $state ne 'WAIT_REVIVE';
        if ($state eq 'WAIT_REVIVE' && flag('championCycleAutoRespawn', 1)
            && time >= $respawn_at) {
            Commands::run('respawn');
            #info('Solicitando respawn.');
            $respawn_at = time + num('championCycleRespawnRetry', 10, 3);
        }
        return;
    }
    if ($state eq 'WAIT_REVIVE') {
        restart_city('Personagem ressuscitou', num('championCycleReturnDelay', 1, 0));
        return;
    }
    if ($state eq 'FARM' && hard_mode() && current_map() ne farm_map()) {
        hard_reset();
        restart_city('Saiu do mapa Hard', 0);
        return;
    }
    return if $state eq 'HALTED' || $state eq 'FARM';
    # A congelacao pode persistir apos @go prontera. Esperar o proprio
    # status do servidor desaparecer antes de interagir com NPCs ou usar skill.
    if (cheffenia_mode() && current_map() eq city_map()
        && $state =~ /\A(?:STEP_START|WAIT_NPC_VISIBLE|HEALER_CLICK_WAIT|SKILL_WAIT|SPHERE_WAIT|NPC_WAIT|ROUTE_NPC)\z/) {
        my $blocked = incapacitating_status();
        if ($blocked) {
            enter_status_recovery($blocked);
            return;
        }
    }
    return if time < $next_at;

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
            transition('STEP_START', num('championCycleCheffeniaAfterStatusDelay', 0.7, 0));
        } elsif (time >= $status_recovery_deadline) {
            stop_with_error("Status '$blocked' permaneceu por tempo excessivo; nao enviei Zen durante o bloqueio.");
        } else {
            transition('WAIT_STATUS_RECOVERY', num('championCycleCheffeniaStatusPollInterval', 0.5, 0.1));
        }
        return;
    }

    if ($state eq 'ASURA_RETURN_WAIT') {
        # Se ja mudou para a cidade, nao reenviar @go.
        if (current_map() eq city_map()) {
            $fast_return = 0;
            $step = 0;
            $attempt = 0;
            transition('STEP_START', num('championCycleStepDelay', 0.7, 0));
        } else {
            #info('Tempo apos Azura encerrado; enviando @go agora.');
            send_asura_go();
        }
    }
    elsif ($state eq 'GO_SEND') {
        # Pode ja ter chegado a cidade entre duas iteracoes.
        if (current_map() eq city_map()) {
            $fast_return = 0;
            $step = 0;
            $attempt = 0;
            transition('STEP_START', num('championCycleStepDelay', 0.7, 0));
            return;
        }
        quiet_ai();
        if (++$go_attempt > num('championCycleGoRetries', 3, 1)) {
            stop_with_error('Nao foi possivel chegar a cidade pelo comando @go');
            return;
        }
        send_go();
        $deadline = time + ($fast_return
            ? num('championCycleAsuraGoRetryInterval', 1.5, 0.2)
            : num('championCycleGoTimeout', 15, 3));
        transition('GO_WAIT', $fast_return ? 0 : num('championCycleGoDelay', 2, 0));
    }
    elsif ($state eq 'GO_WAIT') {
        if (current_map() eq city_map()) {
            $fast_return = 0;
            $step = 0;
            $attempt = 0;
            transition('STEP_START', num('championCycleStepDelay', 0.7, 0));
        } elsif (time >= $deadline) {
            transition('GO_SEND', $fast_return ? 0 : num('championCycleRetryDelay', 3, 0));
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
                if flag('championCycleDebug', 0);
            $awaiting_visible_npc = '';
            transition('STEP_START', 0);
            return;
        }
        if (time >= $deadline) {
            my ($map, $x, $y) = npc_spec($which);
            $awaiting_visible_npc = '';
            retry_or_fail("NPC $which em $map ($x,$y) nao apareceu em " .
                num('championCycleCheffeniaNpcLoadTimeout', 12, 1) .
                ' s; personagem ' . npc_position_text(), 0);
            return;
        }
        # Polling leve; deadline original mantida, nao reiniciada.
        transition('WAIT_NPC_VISIBLE', num('championCycleCheffeniaNpcLoadPollInterval', 0.25, 0.1));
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
        elsif ($step == 1 || $step == 3) {
            if (lc(cfg('championCycleSphereMode', 'zen')) eq 'monk') {
                start_monk_spheres();
            } else {
                return unless cast_skill('championCycleZenSkillID', 'championCycleZenLevel',
                                          401, 1, 'Zen');
            }
            # Para Monk: repetir ate cinco, validando cada esfera recebida.
        }
        elsif ($step == 2) {
            return unless cast_skill('championCycleFurySkillID', 'championCycleFuryLevel',
                                      270, 5, 'Furia');
            # Aguardar confirmacao + consumo das esferas.
        }
        elsif ($step == 5) {
            # O NPC ja estava na lista de atores no ponto de chegada de @go.
            # Tentar conversar direto evita a mesma falha de rota do healer.
            # Cheffenia sempre valida a presenca do NPC antes de iniciar
            # dialogo, mesmo se EntryDirect estiver habilitado.
            if (cheffenia_click_visible() || !teleporter_direct()) {
                return if approach_npc_if_needed('teleporter');
            }
            if (cheffenia_mode() && flag('championCycleCheffeniaSmartEntry', 1)) {
                start_cheffenia_dialog();
                return;
            }
            return unless start_npc('teleporter');
            #info('Teleportador: interacao enviada sem rota.')
                #if flag('championCycleTeleporterDirect', 1);
            $deadline = time + (cheffenia_mode()
                ? num('championCycleCheffeniaEntryTimeout', 35, 5)
                : num('championCycleTeleportTimeout', 35, 5));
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
                if flag('championCycleDebug', 0);
            advance_step();
            return;
        }
        my $spent = time - $healer_recovery_since;
        my $max_wait = num('championCycleCheffeniaHealerRecoveryTimeout', 30, 5);
        my $max_clicks = num('championCycleCheffeniaHealerMaxClicks', 5, 1);
        my $sp = defined($char->{sp}) ? $char->{sp} : '?';
        if ($spent >= $max_wait || ($healer_click_attempts >= $max_clicks && time >= $healer_retry_at)) {
            stop_with_error("Healer nao recuperou SP apos $healer_click_attempts clique(s), SP=$sp (esperado " .
                healer_sp_threshold() . "). Confira status, alcance e resposta do NPC.");
        } elsif (time >= $healer_retry_at) {
            info("Healer ainda sem SP suficiente ($sp/" . healer_sp_threshold() .
                 "); tentando novo clique (" . ($healer_click_attempts + 1) . "/$max_clicks).")
                if flag('championCycleDebug', 0);
            transition('STEP_START', 0);
        } else {
            transition('HEALER_CLICK_WAIT', num('championCycleCheffeniaHealerPollInterval', 0.3, 0.1));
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
            && time >= $npc_task->{time} + num('championCycleHealerClickDelay', 1.2, 0)) {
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
    elsif ($state eq 'SKILL_WAIT') {
        check_prep_skill();
    }
    elsif ($state eq 'SPHERE_WAIT') {
        check_monk_spheres();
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
                    'A renovacao/pagamento automatico ainda nao esta implementada.');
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
    $hard_missing_prep_since = 0;
    $hard_queue_busy_since = 0;
}
sub hard_active {
    return flag('championCycle', 0) && hard_mode() && $state eq 'FARM'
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
# ate o alcance de Azura, incluindo o ponto atual. Tambem mede o alvo em si.
# Nao e uma rota do mapa: obstaculos podem exigir desvios mais longos.
sub hard_approach_min {
    my ($from, $to, $danger, $range) = @_;
    return 0 unless hard_valid_pos($from) && hard_valid_pos($to) && hard_valid_pos($danger);
    my $total = blockDistance($from, $to);
    my $steps = $total > $range ? $total - $range : 0;
    my $min = blockDistance($to, $danger);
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
    # Durante Azura ja enfileirado, verificar o alvo REAL e nao outro mais perto.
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
    return unless flag('championCycle', 0) && hard_mode() && $state eq 'FARM';
    hard_reset();
    $hard_ready_at = time + num('championCycleHardLoadDelay', 0.25, 0);
}
sub hard_teleport {
    my ($reason) = @_;
    hard_cancel_attack();
    # O receiver pode anunciar o mapa antes de a tarefa anterior sair da fila.
    # Nao contabilizar um pedido que o OpenKore ainda nao pode aceitar.
    if (AI::inQueue('NPC', 'teleport')) {
        if (!$hard_queue_busy_since) {
            $hard_queue_busy_since = time;
            info('Hard: fila ocupada; aguardando liberar antes de solicitar fuga.') if flag('championCycleHardDebug', 1);
        }
        if (time - $hard_queue_busy_since >= num('championCycleHardQueueTimeout', 0.8, 0.1)) {
            AI::clear('teleport');
            return restart_city('Fila de teleporte/NPC bloqueada', 0);
        }
        return;
    }
    $hard_queue_busy_since = 0;
    if ($hard_tp_attempts >= num('championCycleHardTeleportMaxAttempts', 2, 1)) {
        notice('Hard: teleporte sem confirmacao; retornando ao healer em vez de repetir indefinidamente.');
        return restart_city('Falha de teleporte', 0);
    }
    AI::ai_useTeleport(1);
    unless (AI::inQueue('teleport')) {
        notice('Hard: teleporte nao entrou na fila; retornando a cidade.');
        return restart_city('Teleporte recusado', 0);
    }
    ++$hard_tp_attempts;
    $hard_wait_map = time + num('championCycleHardTeleportTimeout', 2.5, 0.5);
    info("Hard: TELEPORTE - $reason (tentativa $hard_tp_attempts)") if flag('championCycleHardDebug', 1);
}
sub hard_tick {
    return unless hard_active();
    return if AI::state() == AI::OFF();
    # Nao permitir que a IA automatica escolha outro MVP.
    AI::state(AI::MANUAL()) if AI::state() != AI::MANUAL();
    my $now = time;
    return if $now < $hard_last_scan + num('championCycleHardScanInterval', 0.03, 0);
    $hard_last_scan = $now;
    if ($hard_wait_map) {
        return if $now < $hard_wait_map;
        AI::clear('teleport', 'skill_use');
        return hard_teleport('sem confirmacao do teleporte anterior');
    }
    my %targets = hard_ids('championCycleHardTargets', '1734,1647,1648');
    my %long = hard_ids('championCycleHardLongEscape', '1779,1751,1832');
    my %near = hard_ids('championCycleHardDistanceEscape', '1917,1874,2022');
    die 'Hard: listas vazias ou sobrepostas' if !keys(%targets) || !keys(%long) || !keys(%near)
        || (grep { $long{$_} || $near{$_} } keys %targets) || (grep { $near{$_} } keys %long);
    my $pos = calcPosition($char);
    my $rows = hard_rows(\%targets, \%long, \%near, $pos);
    my $casting = AI::inQueue('skill_use') && defined($hard_target) ? $hard_target : undef;
    my ($action, $mob, $why) = hard_decision($rows, \%targets, \%long, \%near, $pos,
        num('championCycleHardNearImmediate', 5, 1), num('championCycleHardNearApproach', 3, 1),
        num('championCycleHardLongImmediate', 10, 1), num('championCycleHardLongApproach', 6, 1),
        num('championCycleHardAsuraRange', 2, 1), $casting);
    # Nao esperar a janela de carga se ja chegou um perigo prioritario.
    return hard_teleport("$mob->[3] ID $mob->[1] a $mob->[2] celulas; $why") if $action eq 'escape';
    return if $now < $hard_ready_at || AI::inQueue('teleport', 'NPC');
    $hard_queue_busy_since = 0;
    my $strip = hard_strip_status();
    if ($strip) {
        hard_cancel_attack();
        return restart_city("Equipamento removido: $strip", 0);
    }
    my $hp = num('championCycleHardReturnHPPercent', 70, 0);
    if ($hp > 0 && $char->{hp_max} && defined($char->{hp}) && $char->{hp} * 100 < $char->{hp_max} * $hp) {
        hard_cancel_attack();
        return restart_city("HP abaixo de $hp%", 0);
    }
    # Nao trocar um Azura ja enfileirado por outro alvo; fuga continua acima.
    return if AI::inQueue('skill_use') && defined($hard_target);
    if (!defined($char->{spirits}) || $char->{spirits} < 5 || !defined($char->{sp}) || $char->{sp} <= 1) {
        $hard_missing_prep_since ||= $now;
        return if $now - $hard_missing_prep_since < 0.8;
        hard_cancel_attack();
        return restart_city('Sem SP/esferas para Azura', 0);
    }
    $hard_missing_prep_since = 0;
    if ($action eq 'search') { return hard_teleport('nenhum alvo permitido visivel'); }
    if (defined($hard_target) && $hard_target eq $mob->[0]) {
        return hard_teleport('alvo perdido/ataque interrompido ou tempo de aproximacao excedido')
            if !AI::inQueue('attack') || $now - $hard_target_since > num('championCycleHardAttackTimeout', 8, 1);
        return;
    }
    hard_cancel_attack();
    $hard_target = $mob->[0];
    $hard_target_since = $now;
    info("Hard: ALVO $mob->[3] ID $mob->[1] a $mob->[2] celulas; aproximacao liberada") if flag('championCycleHardDebug', 1);
    if (flag('championCycleHardDebug', 1)) {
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
    hard_reset() if hard_mode();
    reset_healer_recovery();
    $status_recovery_deadline = 0;
    $awaiting_visible_npc = '';
    reset_entry_dialog();
    clear_npc();
    clear_pending_skill();
    $state = 'IDLE';
    $fast_return = 0;
    $enabled_before = 0;
    $cheffenia_before = -1;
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
    clear_pending_skill();
    $fast_return = 0;
    Plugins::delHooks($hooks) if $hooks;
    #info('Descarregado.');
}

Plugins::register($PLUGIN, 'Monk/Champion with normal or Cheffenia NPC/prep/Azura cycle',
                  \&on_unload, \&on_reload);
# Versao 10.10: renovacao Hard por Zeny; preserva combate e acesso rapido.
$hooks = Plugins::addHooks(
    ['mainLoop_pre', \&on_main_loop],
    ['AI_pre/manual', \&hard_pre_ai],
    ['Network::Receive::map_changed', \&hard_map_changed],
    ['packet_skilluse', \&on_asura_used],
    ['packet_skilluse', \&on_prep_skill_used],
    ['target_died', \&on_target_died],
    ['self_died', \&on_self_died],
    ['npc_talk_responses', \&on_cheffenia_dialog_event],
    ['packet/npc_talk_continue', \&on_cheffenia_dialog_event],
    ['npc_talk_done', \&on_cheffenia_dialog_event],
);

1;
