#########################################################################
# SkillRain v4 - plugin generico de repeticao de habilidades para OpenKore
# Sem modificacoes no core (Attack.pm).
# Licenca: GPL-2.0-or-later
#########################################################################
package SkillRain;

use strict;
use warnings;
use Plugins;
use Commands;
use Globals qw(%config %monsters $char $net $messageSender $accountID);
use Network;
use AI;
use Skill;
use Utils qw(blockDistance);
use Log qw(message warning);
use Time::HiRes qw(time);

Plugins::register('SkillRain', 'Skill repeats with diagnostic counters', \&on_unload);

my $hooks = Plugins::addHooks(
    ['mainLoop_post',                    \&on_loop],
    ['packet_skilluse',                 \&on_skill_event],
    ['packet_skillfail',                \&on_skill_fail],
    ['Network::Receive::map_changed',   \&on_map_changed],
);
my $commands = Commands::register(
    ['skillrain', 'Show SkillRain diagnostics', \&cmd_status]
);

my @cfg_names = qw(
    skillRain skillRainSkill skillRainLevel skillRainDelayMs
    skillRainTarget skillRainGroundAt skillRainRange skillRainOnlyAttacking
    skillRainMinSP skillRainFailPauseMs skillRainSkipCasting
    skillRainAllowSkillQueue skillRainLog
);

my ($skill, $cfg_signature, $was_enabled) = (undef, undef, 0);
my ($next_send_at, $next_lookup_at, $next_summary_at) = (0, 0, 0);
my ($last_sent_id, $last_send_at, $last_skip) = (undef, undef, 'nenhum');
my $loops = 0;
my $send_count = 0;
my $received_count = 0; # eventos, nao necessariamente uma skill por evento
my $fail_count = 0;
my $gap_sum_ms = 0;
my $gap_count = 0;
my $started_at = time();
my %skips;
my %combat_skips;
# Estatisticas por alvo: nao misturar intervalos entre monstros com velocidade de combate.
my ($combat_id, $combat_name, $combat_started, $combat_first_send,
    $combat_last_send, $combat_sends, $combat_events, $combat_gap_sum, $combat_gaps)
    = (undef, '(nenhum)', undef, undef, undef, 0, 0, 0, 0);

sub reset_combat {
    my ($id, $name, $now) = @_;
    $combat_id = $id;
    $combat_name = $name || '(desconhecido)';
    $combat_started = $now;
    $combat_first_send = undef;
    $combat_last_send = undef;
    ($combat_sends, $combat_events, $combat_gap_sum, $combat_gaps) = (0, 0, 0, 0);
    %combat_skips = ();
}


sub on_unload {
    Plugins::delHook($hooks);
    Commands::unregister($commands);
    message "[SkillRain] Plugin descarregado.\n", 'info';
}

sub on_map_changed {
    $next_send_at = 0;
    undef $last_sent_id;
    undef $last_send_at;
    reset_combat(undef, '(nenhum)', undef);
}

sub skip {
    my ($reason) = @_;
    $last_skip = $reason;
    $skips{$reason}++;
    $combat_skips{$reason}++ if defined($combat_id) && defined(AI::findAction('attack'));
    return;
}

sub enabled {
    return $config{skillRain} && $config{skillRain} =~ /^1$/ ? 1 : 0;
}

sub refresh {
    my ($now) = @_;
    unless (enabled()) {
        if ($was_enabled) {
            message "[SkillRain] Desativado pelo config.txt.\n", 'info';
        }
        $was_enabled = 0;
        undef $skill;
        return 0;
    }

    my $new_sig = join "\x1f", map { defined($config{$_}) ? $config{$_} : '' } @cfg_names;
    if (!$was_enabled || !defined($cfg_signature) || $new_sig ne $cfg_signature
        || (!defined($skill) && $now >= $next_lookup_at)) {
        $cfg_signature = $new_sig;
        $was_enabled = 1;
        undef $skill;
        $next_send_at = 0;
        undef $last_sent_id;

        my $name = defined($config{skillRainSkill}) ? $config{skillRainSkill} : '';
        $name =~ s/^\s+|\s+$//g;
        if ($name ne '') {
            my $candidate = eval { Skill->new(auto => $name) };
            if ($candidate && defined($candidate->getIDN()) && $candidate->getIDN() =~ /^\d+$/ && $candidate->getIDN() > 0) {
                $skill = $candidate;
                message '[SkillRain] Ativo: ' . $skill->getName() . ' (skillID=' . $skill->getIDN()
                    . "). Digite skillrain para diagnostico.\n", 'info';
            } else {
                warning "[SkillRain] Skill desconhecida: $name\n";
            }
        } else {
            warning "[SkillRain] Configure skillRainSkill no config.txt.\n";
        }
        $next_lookup_at = $now + 10;
    }
    return defined($skill) ? 1 : 0;
}

sub num_option {
    my ($name, $default, $min) = @_;
    my $value = $config{$name};
    return $default if !defined($value) || $value !~ /^\d+(?:\.\d+)?$/;
    return ($value < $min) ? $min : 0 + $value;
}

sub on_loop {
    my $now = time();
    if (!refresh($now)) {
        skip('skill_nao_resolvida') if enabled();
        return;
    }
    $loops++;

    # Inspecione a acao corrente, nao toda a fila, e separe as estatisticas
    # por monstro mesmo enquanto aguardamos o proximo intervalo.
    my $action = AI::action() || '';
    my $attack_index = AI::findAction('attack');
    my $attacking = defined($attack_index) ? 1 : 0;
    if ($attacking) {
        my $a = AI::args($attack_index);
        my $target_id = $a && defined($a->{ID}) ? $a->{ID} : undef;
        if (defined($target_id) && (!defined($combat_id) || $combat_id ne $target_id)) {
            my $mob = $monsters{$target_id};
            reset_combat($target_id, $mob ? $mob->{name} : '(desconhecido)', $now);
        }
    }

    my $log = num_option('skillRainLog', 0, 0);
    # Resumo automatico apenas durante combate; nao poluir Kafra/storage.
    if ($log >= 1 && $attacking && $action ne 'storageAuto' && $now >= $next_summary_at) {
        show_status('resumo');
        $next_summary_at = $now + 5;
    }

    return if $now < $next_send_at; # evita contar milhares de bloqueios pelo intervalo
    return skip('fora_do_jogo') unless $net && $net->getState() == Network::IN_GAME();
    return skip('sem_personagem') unless $char && $messageSender;
    return skip('morto_ou_sentado') if $char->{dead} || $char->{sitting};
    return skip('silenciado') if $char->{muted};
    return skip('ai_inativa') unless AI::state() == AI::AUTO();

    # AI::inQueue considera TODA a fila. Uma tarefa 'teleport' antiga ou
    # pendente nao deve bloquear um ataque que esta sendo executado agora.
    # Somente uma tarefa realmente ativa pode impedir as tentativas.
    return skip('tarefa_prioritaria_ativa')
        if $action =~ /^(?:NPC|storageAuto|buyAuto|sellAuto|teleport)$/;
    # Permita repetir a MESMA skill mesmo com uma tarefa skill_use ativa,
    # mas nunca interrompa uma habilidade diferente (cura, teleporte etc).
    # Mode 0: nao enviar com skill_use ativa (comportamento v3).
    # Mode 1: enviar somente se skill_use atual for da MESMA habilidade.
    my $queue_busy = ($action eq 'skill_use');
    my $allow_busy = num_option('skillRainAllowSkillQueue', 1, 0);
    if ($queue_busy) {
        return skip('fila_skill_use') unless $allow_busy && $attacking;
        my $args = AI::args();
        my $handle = $args && defined($args->{skillHandle}) ? $args->{skillHandle} : '';
        my $wanted = $skill->getHandle() || '';
        return skip('outra_skill_ativa') if !$handle || !$wanted || $handle ne $wanted;
    }
    my $skip_cast = num_option('skillRainSkipCasting', 1, 0);
    return skip('conjurando') if $skip_cast && $char->{casting};
    my $only_attacking = num_option('skillRainOnlyAttacking', 1, 0);
    return skip('sem_ataque_na_fila') if $only_attacking && !$attacking;
    if (!$attacking && AI::inQueue(qw(route mapRoute move items_take items_gather take))) {
        return skip('movimentando');
    }

    my $type = lc($config{skillRainTarget} || 'auto');
    my $skill_type = $skill->getTargetType();
    if ($type eq 'auto') {
        return skip('skill_passiva') if defined($skill_type) && $skill_type == Skill::TARGET_PASSIVE();
        $type = defined($skill_type) && $skill_type == Skill::TARGET_SELF() ? 'self'
            : defined($skill_type) && $skill_type == Skill::TARGET_LOCATION() ? 'ground'
            : 'monster';
    }
    return skip('tipo_de_alvo_invalido') unless $type =~ /^(monster|self|ground)$/;

    my $target;
    if ($attacking) {
        my $args = AI::args($attack_index);
        $target = $monsters{$args->{ID}} if $args && defined($args->{ID});
    }
    my $ground_at = lc($config{skillRainGroundAt} || 'target');
    return skip('monstro_nao_encontrado') if ($type eq 'monster' || ($type eq 'ground' && $ground_at ne 'self')) && !$target;

    my $position;
    if ($type eq 'ground') {
        $position = $ground_at eq 'self' ? $char->{pos_to} : $target->{pos_to};
        return skip('posicao_indisponivel') unless $position && defined($position->{x}) && defined($position->{y});
    }
    if ($type eq 'monster' || ($type eq 'ground' && $ground_at ne 'self')) {
        return skip('posicao_indisponivel') unless $char->{pos_to} && $target->{pos_to};
        my $dist = blockDistance($char->{pos_to}, $target->{pos_to});
        my $range = num_option('skillRainRange', 2, 1);
        return skip('fora_de_alcance') if $dist > $range;
    }

    my $owned = $char->getSkillLevel($skill) || 0;
    return skip('habilidade_nao_aprendida') unless $owned > 0;
    my $level = $config{skillRainLevel};
    $level = $owned unless defined($level) && $level =~ /^[1-9]\d*$/;
    $level = $owned if $level > $owned;
    my $need_sp = num_option('skillRainMinSP', 0, 0);
    my $cost = $skill->getSP($level);
    $need_sp = $cost if defined($cost) && $cost > $need_sp;
    return skip('sp_insuficiente') if ($char->{sp} || 0) < $need_sp;

    my $delay_ms = num_option('skillRainDelayMs', 150, 50);
    $next_send_at = $now + ($delay_ms / 1000);
    my $skill_id = $skill->getIDN();
    my $ok = eval {
        if ($type eq 'ground') {
            $messageSender->sendSkillUseLoc($skill_id, $level, $position->{x}, $position->{y});
        } else {
            my $target_id = $type eq 'self' ? $char->{ID} : $target->{ID};
            die "ID de alvo indisponivel\n" unless defined($target_id);
            $messageSender->sendSkillUse($skill_id, $level, $target_id);
        }
        1;
    };
    unless ($ok) {
        warning "[SkillRain] Falha no envio: $@";
        $next_send_at = $now + 1;
        return skip('erro_de_envio');
    }
    $send_count++;
    $last_sent_id = $skill_id;
    if (defined $last_send_at) {
        $gap_sum_ms += ($now - $last_send_at) * 1000;
        $gap_count++;
    }
    $last_send_at = $now;
    if (defined($combat_id) && $attacking) {
        $combat_first_send = $now unless defined($combat_first_send);
        if (defined($combat_last_send)) {
            $combat_gap_sum += ($now - $combat_last_send) * 1000;
            $combat_gaps++;
        }
        $combat_last_send = $now;
        $combat_sends++;
    }
    $last_skip = 'nenhum';
    if ($log >= 2) {
        message '[SkillRain] ENVIO #' . $send_count . ' ' . $skill->getName()
            . " nv.$level ($type) t=" . sprintf('%.3f', $now) . "\n", 'info';
    }
}

sub on_skill_event {
    my ($hook, $args) = @_;
    return unless $skill && $args && defined($args->{skillID}) && defined($args->{sourceID});
    return unless $args->{skillID} == $skill->getIDN();
    return unless defined($accountID) && $args->{sourceID} eq $accountID;
    $received_count++;
    # Bowling Bash pode gerar dano em multiplos monstros no mesmo uso.
    # Conte separadamente apenas eventos contra o alvo selecionado.
    $combat_events++ if defined($combat_id)
        && defined($args->{targetID}) && $args->{targetID} eq $combat_id;
}

sub on_skill_fail {
    my ($hook, $args) = @_;
    return unless enabled() && $skill && $args && defined($args->{skillID});
    return unless $args->{skillID} == $skill->getIDN();
    $fail_count++;
    my $pause_ms = num_option('skillRainFailPauseMs', 250, 0);
    my $pause_until = time() + ($pause_ms / 1000);
    $next_send_at = $pause_until if $pause_until > $next_send_at;
}

sub show_status {
    my ($scope) = @_;
    my $uptime = time() - $started_at;
    $uptime = 0.001 if $uptime <= 0;
    my $avg = $gap_count ? sprintf('%.0f', $gap_sum_ms/$gap_count) . 'ms' : 'n/d';
    my $skill_name = $skill ? $skill->getName() : '(nao encontrada)';
    my @reasons = sort { ($skips{$b} || 0) <=> ($skips{$a} || 0) } keys %skips;
    my $top = join(', ', map { "$_=$skips{$_}" } @reasons[0 .. ($#reasons < 3 ? $#reasons : 3)]);
    $top = 'nenhum' unless length $top;
    my $title = ($scope || '') eq 'resumo' ? '[SkillRain/5s]' : '[SkillRain/status]';
    my $action = AI::action() || '(nenhuma)';
    my $current_skill_handle = $action eq 'skill_use'
        ? ((AI::args() && defined(AI::args()->{skillHandle})) ? AI::args()->{skillHandle} : '(sem_handle)')
        : '-';
    my $combat_avg = $combat_gaps ? sprintf('%.0f', $combat_gap_sum / $combat_gaps) . 'ms' : 'n/d';
    my $attack_active = defined(AI::findAction('attack')) ? 1 : 0;
    my @combat_reasons = sort { ($combat_skips{$b} || 0) <=> ($combat_skips{$a} || 0) } keys %combat_skips;
    my $ctop = join(', ', map { "$_=$combat_skips{$_}" }
        @combat_reasons[0 .. ($#combat_reasons < 2 ? $#combat_reasons : 2)]);
    $ctop = 'nenhum' unless length $ctop;
    message "$title ativo=" . (enabled() ? 1 : 0) . " skill=$skill_name envios=$send_count"
        . " eventos_recebidos=$received_count falhas=$fail_count media_global=$avg"
        . " ciclos=$loops acao_atual=$action skill_atual=$current_skill_handle atacando=$attack_active"
        . " ultimo_bloqueio=$last_skip bloqueios={$top}\n"
        . "[SkillRain/combate] alvo=$combat_name envios_no_alvo=$combat_sends"
        . " eventos_no_alvo=$combat_events media_no_alvo=$combat_avg bloqueios_no_alvo={$ctop}\n", 'info';
}

sub cmd_status {
    my (undef, $args) = @_;
    if (defined($args) && $args =~ /^\s*reset\s*$/i) {
        $loops = $send_count = $received_count = $fail_count = $gap_sum_ms = $gap_count = 0;
        %skips = ();
        undef $last_send_at;
        $last_skip = 'nenhum';
        reset_combat(undef, '(nenhum)', undef);
        message "[SkillRain] Estatisticas zeradas.\n", 'info';
    }
    show_status('manual');
}

1;
