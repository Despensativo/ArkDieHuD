# Aprendizados Históricos (`swift-sensors`)

## [AL-PROJ-001] `idevicesyslog` (`syslog_relay`) não entrega linhas `metal-HUD:` no iPadOS 27+
- **Sintoma:** Com cabo USB conectado, `idevicesyslog -u <UDID>` fica bloqueado sem emitir eventos `os_log` (`metal-HUD:`), impedindo o envio de FPS ao vivo para `/api/metal-hud`.
- **Causa-raiz:** Nas versões recentes do iOS/iPadOS (17–27+), logs unificados `os_log` do Metal Performance HUD trafegam pelo serviço `com.apple.os_trace_relay` e não pelo legado `com.apple.syslog_relay`.
- **Solução permanente:** Em `resolve_syslog_command`, priorizar sempre `pymobiledevice3.services.os_trace.OsTraceService` tentando `create_using_usbmux` primeiro (USB/Wi-Fi Sync) e `create_using_tcp` em seguida (Wi-Fi LAN direto), deixando `idevicesyslog` apenas como último recurso quando `pymobiledevice3` não puder ser usado.

## [AL-PROJ-002] Ajustes nativos do `HUD Metal` (`Escala`, `Métricas` e `Opacidade`) sobrevivem ao minimizar/voltar ao jogo
- **Sintoma:** Variáveis `MTL_HUD_ELEMENTS`, `MTL_HUD_SCALE` e `MTL_HUD_OPACITY` injetadas via `devicectl` são descartadas quando jogos Unreal/Metal recriam a `CAMetalLayer` ao retornar do background, exibindo o HUD completo da Apple.
- **Causa-raiz:** Ao recriar a camada gráfica após background/foreground, o Metal Performance HUD lê as preferências globais salvas em `Ajustes -> Desenvolvedor -> HUD Metal` (exige `Modo Desenvolvedor` ativo), incluindo `Escala`, `Métricas` individuais (`FPS`), `Registrar Desempenho do Metal` e `Opacidade`, mesmo quando `Mostrar HUD de Desempenho do Metal` está desligado.
- **Solução permanente:** Ativar o `Modo Desenvolvedor` e configurar em `Ajustes -> Desenvolvedor -> HUD Metal` (mantendo `Mostrar HUD` desligado): `Escala` mínima, apenas `FPS` em `Métricas`, `Registrar Desempenho do Metal` ligado e `Opacidade` desejada (`100%` para ver mini FPS na tela, ou `0%` para ocultar 100% e ver apenas no `:8787`).

## [AL-PROJ-003] `metal-HUD:` via `OsTraceService` redige `gpu-time` e `present-interval` como `<private>`
- **Sintoma:** Tentativa de extrair `GPU ms` (`gputime`) e `present-interval` por frame das linhas `metal-HUD:` vindas de `com.apple.os_trace_relay` (`OsTraceService`) recebe literalmente `metal-HUD: <frame>,<vram>,<ram><private>`.
- **Causa-raiz:** Em `libMTLHud.dylib` (`subsystem: com.apple.metal.hud`, `category: Logging`), os 3 primeiros campos são escalares públicos (`frame`, `VRAM MB`, `RAM MB`), mas o sufixo de tempos por frame é formatado como string dinâmica sem `{public}`. Em apps da App Store no iOS/iPadOS sem jailbreak, o `logd` redige a string como `<private>` mesmo sem a flag `NO_SENSITIVE` (`StreamFlags=0x124`), e perfis `.mobileconfig` não assinados com `com.apple.system.logging` (`Enable-Private-Data`) são rejeitados no iOS/iPadOS.
- **Solução permanente:** Não presumir `gpuTimeMs` na ponte `OsTraceService` (`--stream-web`); manter o parser focado em `frame_num`, `VRAM MB` e `RAM MB` e deixar o `GPU ms` visível no overlay nativo do Metal HUD (`--preset minimal` ou `--preset fps-gpu`) quando for necessário inspecionar tempo de GPU.
