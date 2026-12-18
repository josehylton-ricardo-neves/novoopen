# SkillRain v4 (experimental) — OpenKore

O plugin usa o sistema normal de envio de habilidades do OpenKore e nao precisa modificar `src/AI/Attack.pm` nem abrir cliente grafico. **Nao ha garantia de aumentar a quantidade de usos aceitos pelo servidor**: cast, cooldown, animacao, limitacoes do servidor e latencia continuam valendo. O codigo nao altera o servidor.

## Correcao no diagnostico reportado

Durante uso da Kafra, `acao_atual=storageAuto`, muitos bloqueios `tarefa_prioritaria_ativa` e `envios=0` sao o comportamento esperado: o plugin nao deve atacar durante armazenamento. `skillRainLog 1` e `2` so geram resumo automatico quando ha ataque na fila (o comando manual `skillrain` permanece sempre disponivel).

No combate, o log anterior indicava `acao_atual=skill_use`, `fila_skill_use=72`, `media_no_alvo=699ms`, embora `skillRainDelayMs=100`. Na v4, `skillRainAllowSkillQueue 1` permite a tentativa enquanto `skill_use` esta ativa **apenas se a tarefa for da mesma skill** (`skillHandle` igual); continua bloqueando outras habilidades, como Teleport e cura. O comando `skillrain` agora mostra `skill_atual=` para verificar.

## Instalar

1. Faça backup do plugin antigo e copie `SkillRain/SkillRain.pl` para `plugins/SkillRain/SkillRain.pl`.
2. Adicione as configuracoes de `config-exemplo.txt` ao `control/config.txt`.
3. No teste inicial, desative outro `attackSkillSlot` que use Bowling Bash; mantenha `attackUseWeapon 1` para a IA procurar e perseguir o monstro.
4. Reinicie o OpenKore. Se houver alteracao feita anteriormente por um patch `Fast Bowling Bash` no core, restaure `Attack.pm` ao original antes de testar.

## Como testar

- Antes de atacar, `skillrain reset`.
- Com o mesmo monstro ainda vivo, `skillrain`.
- Observe `acao_atual`, `skill_atual`, `media_no_alvo`, `envios_no_alvo`, `eventos_no_alvo` e `bloqueios_no_alvo`.
- Se o envio continuar lento, verifique qual bloqueio e predominante. Se estiver perto de 100ms mas o dano ainda for lento, pode ser limitacao do servidor.
- Para reduzir log automatico, `skillRainLog 0`. Para resumo apenas durante combate, `skillRainLog 1`. `skillRainLog 2` inclui cada envio.
- Se `skill_atual=(sem_handle)` ou diferente de `KN_BOWLINGBASH`, a v4 intencionalmente nao passa por cima da fila; envie esse log para investigar a origem.

### Limitacoes importantes

- `skillRainAllowSkillQueue 0` restaura o bloqueio do modo v3.
- `skillRainAllowSkillQueue 1` **nao** desliga o fluxo normal de `Task::UseSkill`; um outro `attackSkillSlot` da mesma skill pode duplicar tentativas de uso e gerar conflito. Prefira desativar esse outro slot.
- Intervalos sao entre tentativas de envio, nao entre efeitos confirmados pelo servidor.
- `eventos_recebidos` refere-se a eventos de dano da habilidade e nao a casts independentes. Uma area pode produzir varios eventos por uso; `eventos_no_alvo` conta apenas os eventos do alvo selecionado.
- Os intervalos sao agendados pelo loop principal Perl e nao sao hard real-time.
- Checagens de SP, distancia e requisitos especiais dependem das informacoes que o OpenKore conhece.
- V4 validada com `perl -c` e testes simulados, nao com o servidor ThanatosRO.
