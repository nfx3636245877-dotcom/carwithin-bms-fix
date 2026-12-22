import UIKit
import Photos

/// 开源致谢页面（仅保留开源项目署名，不含上游个人联系方式或外部赞赏名单）。
final class ContributionsViewController: UITableViewController {
    private let projects: [(name: String, note: String, url: String)] = [
        ("xmz28/CarWithin", "核心框架（GPL-3.0-or-later）", "https://github.com/xmz28/CarWithin"),
        ("zyfzsi/NinebotDash", "主题引擎与素材（GPL-3.0-only）", "https://github.com/zyfzsi/NinebotDash")
    ]

    init() { super.init(style: .insetGrouped); title = CWL("赞赏与支持") }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 56
        tableView.cellLayoutMarginsFollowReadableWidth = true
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 1 ? projects.count : 1
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? CWL("开源致谢") : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        if indexPath.section == 0 {
            cell.selectionStyle = .none
            content.image = UIImage(systemName: "heart.circle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.text = CWL("感谢每一位同行者")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.secondaryText = CWL("NFX car 基于以下开源项目构建，感谢原作者与开源社区的贡献。")
        } else {
            let item = projects[indexPath.row]
            content.text = item.name
            content.secondaryText = CWL(item.note)
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityTraits.insert(.link)
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.section == 1, projects.indices.contains(indexPath.row),
              let url = URL(string: projects[indexPath.row].url) else { return }
        UIApplication.shared.open(url)
    }
}

/// 微信赞赏页（仅展示 NFX 本人微信赞赏码）。
final class DeveloperSupportViewController: UITableViewController {
    private var savingQRCode = false

    init() {
        super.init(style: .insetGrouped)
        title = CWL("请我喝杯咖啡")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 180
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 2 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory ||
            previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle {
            tableView.reloadData()
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        cell.selectionStyle = .none
        if indexPath.section == 0 {
            var content = cell.defaultContentConfiguration()
            content.text = CWL("感谢你对开发与维护的支持")
            content.textProperties.font = .preferredFont(forTextStyle: .headline)
            content.textProperties.numberOfLines = 0
            content.secondaryText = CWL("赞赏完全自愿，感谢每一份心意。")
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
            return cell
        }
        let card = paymentCard()
        cell.backgroundColor = .clear
        card.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor),
            card.topAnchor.constraint(equalTo: cell.contentView.topAnchor),
            card.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor)
        ])
        return cell
    }

    private func paymentCard() -> UIView {
        let card = UIView()
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 20
        card.layer.cornerCurve = .continuous
        let title = UILabel()
        title.text = CWL("微信赞赏")
        title.font = .preferredFont(forTextStyle: .headline)
        title.adjustsFontForContentSizeCategory = true
        title.textAlignment = .center
        title.numberOfLines = 0
        let image = UIImageView(image: UIImage(named: "support-wechat.png"))
        image.contentMode = .scaleAspectFit
        image.backgroundColor = .white
        image.layer.cornerRadius = 12
        image.clipsToBounds = true
        image.translatesAutoresizingMaskIntoConstraints = false
        image.heightAnchor.constraint(equalTo: image.widthAnchor).isActive = true
        image.isAccessibilityElement = true
        image.accessibilityLabel = CWL("微信赞赏码")
        image.isUserInteractionEnabled = true
        image.accessibilityTraits.insert(.button)
        image.accessibilityHint = CWL("轻点保存，长按确认保存")
        let tap = UITapGestureRecognizer(target: self, action: #selector(tappedQRCode))
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(heldQRCode(_:)))
        tap.require(toFail: hold)
        image.addGestureRecognizer(hold)
        image.addGestureRecognizer(tap)
        var configuration = UIButton.Configuration.tinted()
        configuration.title = CWL("保存赞赏码")
        configuration.image = UIImage(systemName: "arrow.down.to.line")
        configuration.imagePadding = 5
        configuration.baseForegroundColor = .systemGreen
        configuration.baseBackgroundColor = .systemGreen
        configuration.cornerStyle = .capsule
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var result = incoming
            result.font = UIFont.preferredFont(forTextStyle: .subheadline)
            return result
        }
        let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            self?.saveQRCode()
        })
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        let stack = UIStackView(arrangedSubviews: [title, image, button])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14)
        ])
        return card
    }

    @objc private func tappedQRCode() { saveQRCode() }

    @objc private func heldQRCode(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let prompt = UIAlertController(title: CWL("保存二维码图片？"),
            message: CWL("保存到系统相册，方便稍后在支付应用中扫码。"), preferredStyle: .alert)
        prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
        prompt.addAction(UIAlertAction(title: CWL("保存到相册"), style: .default) { [weak self] _ in self?.saveQRCode() })
        present(prompt, animated: true)
    }

    private func saveQRCode() {
        guard !savingQRCode, let image = UIImage(named: "support-wechat.png") else { return }
        savingQRCode = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { savingQRCode = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                let prompt = UIAlertController(title: CWL("需要保存照片的权限"),
                    message: CWL("请在系统设置中允许 NFX car 添加照片，然后重试。"), preferredStyle: .alert)
                prompt.addAction(UIAlertAction(title: CWL("取消"), style: .cancel))
                prompt.addAction(UIAlertAction(title: CWL("打开设置"), style: .default) { _ in
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                })
                present(prompt, animated: true)
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
                showNotice(CWL("已保存到相册"), CWL("可在微信「扫一扫」中从相册选择这张赞赏码。"))
            } catch {
                showNotice(CWL("保存失败"), CWL("请稍后重试，或检查相册权限及可用存储空间。"))
            }
        }
    }

    private func showNotice(_ title: String, _ message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: CWL("好"), style: .default))
        present(alert, animated: true)
    }
}

/// 关注作者（NFX 抖音二维码 + 抖音号一键复制与保存）。
final class AuthorDouyinViewController: UIViewController {
    private let douyinID = "56543000156"
    private var saving = false

    override func viewDidLoad() {
        super.viewDidLoad()
        title = CWL("关注作者")
        navigationItem.largeTitleDisplayMode = .never
        view.backgroundColor = .systemGroupedBackground

        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scroll)

        let card = UIStackView()
        card.axis = .vertical
        card.spacing = 14
        card.alignment = .center
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 22, leading: 20, bottom: 22, trailing: 20)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 24
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(card)

        let nameLabel = UILabel()
        nameLabel.text = "NFX · 抖音"
        nameLabel.font = .preferredFont(forTextStyle: .title2)
        nameLabel.adjustsFontForContentSizeCategory = true

        let idLabel = UILabel()
        idLabel.text = "抖音号：\(douyinID)"
        idLabel.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
        idLabel.textColor = .secondaryLabel

        let qrView = UIImageView(image: UIImage(named: "support-douyin.png"))
        qrView.contentMode = .scaleAspectFit
        qrView.layer.cornerRadius = 16
        qrView.layer.cornerCurve = .continuous
        qrView.clipsToBounds = true
        qrView.translatesAutoresizingMaskIntoConstraints = false

        var copyCfg = UIButton.Configuration.filled()
        copyCfg.title = "复制抖音号"
        copyCfg.image = UIImage(systemName: "doc.on.doc")
        copyCfg.imagePadding = 6
        copyCfg.cornerStyle = .capsule
        let copyBtn = UIButton(configuration: copyCfg, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            UIPasteboard.general.string = self.douyinID
            self.notice("已复制抖音号", "抖音号 \(self.douyinID) 已复制，打开抖音搜索即可关注 NFX。")
        })

        var saveCfg = UIButton.Configuration.tinted()
        saveCfg.title = "保存二维码"
        saveCfg.image = UIImage(systemName: "arrow.down.to.line")
        saveCfg.imagePadding = 6
        saveCfg.cornerStyle = .capsule
        let saveBtn = UIButton(configuration: saveCfg, primaryAction: UIAction { [weak self] _ in
            self?.saveDouyinQR()
        })

        let btnRow = UIStackView(arrangedSubviews: [copyBtn, saveBtn])
        btnRow.axis = .horizontal
        btnRow.spacing = 10
        btnRow.distribution = .fillEqually
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        var openCfg = UIButton.Configuration.tinted()
        openCfg.title = "打开抖音 App"
        openCfg.image = UIImage(systemName: "arrow.up.right")
        openCfg.imagePadding = 6
        openCfg.cornerStyle = .capsule
        let openBtn = UIButton(configuration: openCfg, primaryAction: UIAction { [weak self] _ in
            guard let url = URL(string: "snssdk1128://") else { return }
            UIApplication.shared.open(url) { ok in
                if !ok {
                    DispatchQueue.main.async {
                        self?.notice("未检测到抖音 App", "可复制抖音号 \(self?.douyinID ?? "") 或保存二维码后在抖音中扫一扫。")
                    }
                }
            }
        })
        openBtn.translatesAutoresizingMaskIntoConstraints = false

        [nameLabel, idLabel, qrView, btnRow, openBtn].forEach { card.addArrangedSubview($0) }

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            card.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            card.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            card.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
            card.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),

            qrView.widthAnchor.constraint(equalTo: card.layoutMarginsGuide.widthAnchor, multiplier: 0.85),
            qrView.heightAnchor.constraint(equalTo: qrView.widthAnchor, multiplier: 1.495),
            btnRow.widthAnchor.constraint(equalTo: card.layoutMarginsGuide.widthAnchor),
            openBtn.widthAnchor.constraint(equalTo: card.layoutMarginsGuide.widthAnchor),
            copyBtn.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            openBtn.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
    }

    private func saveDouyinQR() {
        guard !saving, let image = UIImage(named: "support-douyin.png") else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                notice("无法保存到相册", "请在系统设置中允许 NFX car 添加照片。")
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
                notice("已保存到相册", "打开抖音「扫一扫」从相册选择即可关注 NFX。")
            } catch {
                notice("保存失败", error.localizedDescription)
            }
        }
    }

    private func notice(_ title: String, _ message: String) {
        let ac = UIAlertController(title: title, message: message, preferredStyle: .alert)
        ac.addAction(UIAlertAction(title: CWL("好"), style: .default))
        present(ac, animated: true)
    }
}
