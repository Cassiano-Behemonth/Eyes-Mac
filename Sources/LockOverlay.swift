import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// Painel sem borda que cobre a tela inteira e recebe o teclado.
///
/// É um painel "não ativante": vira a janela do teclado mesmo quando o macOS não deixa o Eye virar o
/// app ativo (acontece logo depois de acordar ou de desbloquear). Uma janela comum, nessa hora, não
/// virava: o teclado ia pro app de trás e o macOS pausava a digital, e não tinha como sair.
final class LockWindow: NSPanel {
    var keyHandler: ((NSEvent) -> Void)?
    /// Só a janela principal (a da digital) pega o teclado: se a de outro monitor pegasse com um
    /// clique, o macOS pausaria a digital.
    var isPrimary = false

    override var canBecomeKey: Bool { isPrimary }
    override var canBecomeMain: Bool { isPrimary }

    override func keyDown(with event: NSEvent) { keyHandler?(event) }
    // Engole atalhos com ⌘ (⌘Q, ⌘W, ⌘H…)
    override func performKeyEquivalent(with event: NSEvent) -> Bool { true }
}

/// A tela de bloqueio: um olho por monitor, senha do macOS para sair.
final class LockOverlay {
    var onUnlock: (() -> Void)?

    private let safeMode: Bool
    private var windows: [LockWindow] = []
    private var eyes: [EyeView] = []
    /// A janela que recebe o teclado e mostra a digital.
    private var primary: LockWindow?
    private var password = ""
    private var verifying = false
    private var lastKey = Date()
    private var clearTimer: Timer?
    private var watchdog: Timer?
    private var observers: [NSObjectProtocol] = []
    private var unlocking = false
    private var finished = false
    private var touchContext: LAContext?
    private var touchView: LAAuthenticationView?
    private var lastTouchError: LAError.Code?
    private var lastTouchRetry = Date.distantPast
    /// Desde quando o olho está sem teclado (nil = com teclado).
    private var keyLostAt: Date?
    /// Quando pedimos a tela de bloqueio do macOS por não conseguir o teclado de volta.
    private var handedOffAt: Date?

    init(safeMode: Bool) {
        self.safeMode = safeMode
    }

    func show() {
        // Precisa continuar como agente (sem ícone no Dock): o macOS só deixa janelas de apps
        // agente entrarem no Space de outro app em tela cheia (vídeo, apresentação…).
        // A prévia pode ter deixado o app como .regular.
        NSApp.setActivationPolicy(.accessory)
        buildWindows()

        var options: NSApplication.PresentationOptions = [
            .hideDock, .hideMenuBar, .disableProcessSwitching, .disableHideApplication,
            .disableAppleMenu, .disableSessionTermination,
        ]
        if !safeMode { options.insert(.disableForceQuit) }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.presentationOptions = options
        focus()
        NSCursor.hide()
        startTouchID()
        // Depois de cobrir a tela: carregar o MediaRemote não pode atrasar o bloqueio.
        DispatchQueue.main.async { Self.pauseMedia() }

        // Se outro app roubar o foco, pega de volta.
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier != ProcessInfo.processInfo.processIdentifier { self?.focus() }
        })
        // Monitor plugado/desplugado: refaz as janelas.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, !self.unlocking else { return }
            self.buildWindows()
            self.focus()
            self.startTouchID()
        })

        clearTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !self.password.isEmpty, Date().timeIntervalSince(self.lastKey) > 15 else { return }
            self.password = ""
            self.eyes.forEach { $0.eye.setPassword(length: 0) }
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.checkInput() }
        RunLoop.main.add(t, forMode: .common)
        watchdog = t

        Log.write("bloqueou (\(windows.count) monitor(es))")
    }

    /// Atualiza para onde os olhos olham. `point` em -1...1, nil = ninguém.
    func track(_ point: CGPoint?, closeness: CGFloat) {
        for view in eyes {
            view.eye.target = point
            view.eye.closeness = closeness
        }
    }

    /// Pega o teclado de volta e reinicia a digital (depois de o Mac acordar, por exemplo).
    func resume() {
        guard !unlocking else { return }
        if MacSession.isLocked {
            yieldToSystem()
            return
        }
        keyLostAt = nil
        handedOffAt = nil
        focus()
        startTouchID()
    }

    /// Sai sem pedir senha: o usuário já se autenticou em outro lugar (na tela do macOS).
    func dismiss() {
        guard !unlocking else { return }
        unlock("pela tela do macOS")
    }

    /// A tela de bloqueio do macOS entrou: o olho sai da frente na hora, sem animação, pra ela
    /// receber o teclado e a digital (por baixo do olho ninguém a vê). Ela já pede a senha.
    func yieldToSystem() {
        exitNow("a tela de bloqueio do macOS assumiu; o olho saiu da frente")
    }

    /// Sai na hora, sem senha e sem animação (atalho de emergência, tela do macOS na frente).
    func exitNow(_ reason: String) {
        guard !finished else { return }
        Log.write(reason)
        unlocking = true
        stopTouchID()
        finish()
    }

    private func buildWindows() {
        windows.forEach { $0.orderOut(nil) }
        eyes.forEach { $0.stop() }
        windows = []
        eyes = []

        let mainScreen = NSScreen.main ?? NSScreen.screens.first
        for screen in NSScreen.screens {
            let window = LockWindow(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.isPrimary = screen == mainScreen
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
            window.backgroundColor = .black
            window.isOpaque = true
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.keyHandler = { [weak self] event in self?.handleKey(event) }

            let view = EyeView(frame: NSRect(origin: .zero, size: screen.frame.size))
            if Self.touchIDAvailable { view.eye.hintText = "digite sua senha ou use a digital" }
            window.contentView = view
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                window.animator().alphaValue = 1
            }
            windows.append(window)
            eyes.append(view)
        }
        primary = windows.first { $0.isPrimary } ?? windows.first
        primary?.isPrimary = true
    }

    private func focus() {
        NSApp.activate(ignoringOtherApps: true)
        // Painel não ativante: vira a janela do teclado mesmo se o macOS recusar ativar o Eye.
        primary?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Vigia do teclado

    /// Duas vezes por segundo: o teclado e a digital ainda chegam até o olho? Se não, tenta pegar
    /// de volta; se não conseguir, chama a tela de bloqueio do macOS, que sempre recebe os dois.
    /// Nunca pode sobrar um olho na frente sem nenhum jeito de sair.
    private func checkInput() {
        guard !unlocking else { return }
        if MacSession.isLocked {
            yieldToSystem()
            return
        }
        let now = Date()
        if primary?.isKeyWindow == true {
            if let lost = keyLostAt {
                Log.write(String(format: "teclado de volta depois de %.1fs", now.timeIntervalSince(lost)))
                keyLostAt = nil
                handedOffAt = nil
                // O macOS pausa a digital quando a janela perde o teclado: recomeça.
                startTouchID()
            } else if touchContext == nil, now.timeIntervalSince(lastTouchRetry) >= 3 {
                // Ex.: logo depois de acordar, a digital pode ter vindo "indisponível".
                lastTouchRetry = now
                startTouchID()
            }
            return
        }

        if keyLostAt == nil {
            keyLostAt = now
            Log.write("o olho perdeu o teclado (app na frente: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"))")
        }
        focus()
        guard let lost = keyLostAt, now.timeIntervalSince(lost) >= 3,
              handedOffAt.map({ now.timeIntervalSince($0) >= 10 }) ?? true
        else { return }
        // Quando a tela do macOS entrar, o olho sai da frente (MacSession.isLocked, acima).
        handedOffAt = now
        Log.write(String(format: "sem teclado há %.0fs: chamando a tela de bloqueio do macOS", now.timeIntervalSince(lost)))
        if !MacSession.lock() { Log.write("não achei como chamar a tela de bloqueio do macOS") }
    }

    // MARK: - Senha

    private func handleKey(_ event: NSEvent) {
        guard !verifying, !unlocking else { return }
        lastKey = Date()

        switch event.keyCode {
        case 36, 76: // return, enter
            submit()
            return
        case 51: // delete
            if !password.isEmpty { password.removeLast() }
        case 53: // esc
            password = ""
        default:
            let typed = (event.characters ?? "").filter { !$0.isNewline && $0.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 } }
            if password.count < 256 { password += typed }
        }
        eyes.forEach { $0.eye.setPassword(length: password.count) }
    }

    private func submit() {
        guard !password.isEmpty else { return }
        verifying = true
        let attempt = password
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Auth.verify(attempt)
            DispatchQueue.main.async {
                self.verifying = false
                guard !self.unlocking else { return }
                self.password = ""
                if ok {
                    self.unlock("pela senha")
                } else {
                    Log.write("senha errada")
                    self.eyes.forEach {
                        $0.eye.anger()
                        $0.eye.setPassword(length: 0, shake: true)
                    }
                }
            }
        }
    }

    // MARK: - Touch ID

    private static var touchIDAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    /// Fica esperando a digital enquanto a tela estiver bloqueada. O LAAuthenticationView
    /// substitui o diálogo do sistema, que ficaria escondido atrás das nossas janelas.
    /// Ele só funciona enquanto a janela dele tiver o teclado: por isso fica sempre na principal.
    private func startTouchID() {
        stopTouchID()
        guard !unlocking else { return }
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil),
              let host = primary?.contentView
        else { return }

        let view = LAAuthenticationView(context: context, controlSize: .small)
        let side: CGFloat = 22
        view.frame = NSRect(x: (host.bounds.width - side) / 2, y: host.bounds.height * 0.17, width: side, height: side)
        host.addSubview(view)
        touchContext = context
        touchView = view

        context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: "desbloquear o Eye") { ok, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.touchContext === context, !self.unlocking else { return }
                if ok {
                    self.unlock("pela digital")
                    return
                }
                let code = (error as? LAError)?.code
                if code != self.lastTouchError, code != .appCancel {
                    self.lastTouchError = code
                    Log.write("digital: \(error?.localizedDescription ?? "erro") (\(code.map { String($0.rawValue) } ?? "?"))")
                }
                switch code {
                case .biometryLockout, .biometryNotAvailable, .biometryNotEnrolled:
                    // Só a senha resolve agora (o vigia tenta a digital de novo de tempos em tempos).
                    self.stopTouchID()
                    return
                case .authenticationFailed:
                    self.eyes.forEach { $0.eye.anger() }
                default:
                    break
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    guard let self, self.touchContext === context else { return }
                    self.startTouchID()
                }
            }
        }
    }

    private func stopTouchID() {
        let context = touchContext
        touchContext = nil
        context?.invalidate()
        touchView?.removeFromSuperview()
        touchView = nil
    }

    private func unlock(_ how: String) {
        unlocking = true
        Log.write("desbloqueou \(how)")
        stopTouchID()
        eyes.forEach { $0.eye.setPassword(length: 0) }
        // A animação de fechar anda com o refresh da tela. Se ele parar (tela apagando, coberta pela
        // do macOS), sai assim mesmo: antes o olho ficava preso aqui, já sem digital e ignorando o teclado.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, !self.finished else { return }
            Log.write("a animação de fechar não terminou; saindo assim mesmo")
            self.finish()
        }
        let group = DispatchGroup()
        for view in eyes {
            group.enter()
            view.eye.close { group.leave() }
        }
        group.notify(queue: .main) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.35
                self.windows.forEach { $0.animator().alphaValue = 0 }
            }, completionHandler: {
                self.finish()
            })
        }
    }

    /// Fecha tudo e avisa; pode ser chamado mais de uma vez.
    private func finish() {
        guard !finished else { return }
        finished = true
        teardown()
        onUnlock?()
    }

    private func teardown() {
        stopTouchID()
        clearTimer?.invalidate()
        watchdog?.invalidate()
        observers.forEach {
            NSWorkspace.shared.notificationCenter.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
        }
        observers = []
        eyes.forEach { $0.stop() }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        eyes = []
        primary = nil
        NSApp.presentationOptions = []
        NSCursor.unhide()
    }

    /// Pausa o que estiver tocando (vídeo no navegador, Música, Spotify…) pelo MediaRemote,
    /// o mesmo caminho da tecla ⏯. É "pausar", não "alternar": não liga nada que estava parado.
    private static func pauseMedia() {
        guard let bundle = CFBundleCreate(kCFAllocatorDefault,
                                          URL(fileURLWithPath: "/System/Library/PrivateFrameworks/MediaRemote.framework") as CFURL),
              let ptr = CFBundleGetFunctionPointerForName(bundle, "MRMediaRemoteSendCommand" as CFString)
        else { return }
        typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool
        let send = unsafeBitCast(ptr, to: SendCommand.self)
        _ = send(1, nil)  // kMRPause
    }
}
