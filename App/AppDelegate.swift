import UIKit
#if !targetEnvironment(macCatalyst)
import AppIntents

@available(iOS 16.0, *)
struct OpenCarWithinIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 CarWithin"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // Shortcuts brings the app forward. Projection follows its own settings.
        .result()
    }
}

@available(iOS 16.0, *)
struct StartCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "开始 CarPlay 投屏"
    static let description = IntentDescription("打开 CarWithin 并立即启动本机 CarPlay 投屏，可用于快捷指令自动化。")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.dispatchShortcutURL(URL(string: "carwithin://start")!)
        return .result()
    }
}

@available(iOS 16.0, *)
struct SilentStartCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "无感后台启动 CarPlay（实验）"
    static let description = IntentDescription("不切到前台，尝试在后台静默启动或重连 CarPlay 投屏。")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.dispatchSilentStart()
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 CarPlay 投屏"
    static let description = IntentDescription("在后台静默停止当前 CarWithin CarPlay 投屏，不打断当前界面。")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.dispatchSilentStop()
        return .result()
    }
}
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BikeProximityWakeup.shared.activateIfEnabled()
        return true
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverController: ReceiverViewController?
    private static weak var sharedController: ReceiverViewController?
    private static var pendingShortcutURL: URL?

    @MainActor
    static func dispatchShortcutURL(_ url: URL) {
        if let controller = sharedController {
            controller.handleProjectionURL(url)
        } else {
            pendingShortcutURL = url
        }
    }

    @MainActor
    static func dispatchSilentStart() {
        if let controller = sharedController {
            controller.triggerSilentShortcutStart()
        } else {
            pendingShortcutURL = URL(string: "carwithin://start")
        }
    }

    @MainActor
    static func dispatchSilentStop() {
        if let controller = sharedController {
            controller.triggerSilentShortcutStop()
        } else {
            pendingShortcutURL = nil
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = ReceiverViewController()
        receiverController = controller
        Self.sharedController = controller
        let navigation = UINavigationController(rootViewController: controller)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        let initialURL = connectionOptions.urlContexts.first?.url ?? Self.pendingShortcutURL
        Self.pendingShortcutURL = nil
        if let url = initialURL { controller.handleProjectionURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
