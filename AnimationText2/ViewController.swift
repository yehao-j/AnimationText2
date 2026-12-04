import UIKit

final class ViewController: UIViewController {
    private var metalView: MetalAnimationView!
    private let statsLabel = UILabel()
    private let detailLabel = UILabel()
    private let standaloneIndicator = UIActivityIndicatorView(style: .medium)
    private let inlineSpinnerIndicator = UIActivityIndicatorView(style: .medium)
    private var streamingBatches: [[MetalAnimationItem]] = []
    private var streamingWorkItem: DispatchWorkItem?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1)
        
        var config = AnimationConfig()
        config.showsRandomLineColors = true
        let metalView = MetalAnimationView(
            frame: CGRect(x: 20, y: 100, width: view.bounds.width - 40, height: 0),
            contentHeight: 200, configuration: config)
        metalView.backgroundColor = .clear
//        metalView.layer.borderWidth = 1
//        metalView.layer.borderColor = UIColor.green.cgColor
        view.addSubview(metalView)

        
        metalView.onRenderedContentHeight = {
            print("-----", $0)
        }
        self.metalView = metalView

        let firstBadge = makeBadge(title: "UI1", color: UIColor(red: 0.16, green: 0.48, blue: 0.78, alpha: 1))
        let secondBadge = makeBadge(title: "UI", color: UIColor(red: 0.16, green: 0.48, blue: 0.78, alpha: 1))
        let gpuBadge = makeBadge(title: "GPU", color: UIColor(red: 0.84, green: 0.38, blue: 0.16, alpha: 1))
        let viewBadge = makeBadge(title: "VIEW", color: UIColor(red: 0.32, green: 0.58, blue: 0.32, alpha: 1))
        let spinnerBox = makeInlineSpinnerBox(indicator: inlineSpinnerIndicator)
        for inlineView in [firstBadge, gpuBadge, viewBadge, spinnerBox] {
            inlineView.layer.shadowColor = UIColor.red.cgColor
            inlineView.layer.shadowOpacity = 0.65
            inlineView.layer.shadowRadius = 5
            inlineView.layer.shadowOffset = CGSize(width: -10, height: 10)
        }
        streamingBatches = DemoText.streamingBatches(
            inlineViews: [firstBadge, secondBadge, gpuBadge, viewBadge],
            inlineSpinner: spinnerBox,
            inlineIndicator: inlineSpinnerIndicator,
            standaloneView: makeStandaloneView(),
            standaloneIndicator: standaloneIndicator
        )

        configureHUD()
        metalView.onStats = { [weak self] snapshot in
            self?.statsLabel.text = String(
                format: "进程 CPU  %.1f%%   ·   %.0f FPS",
                snapshot.processCPU,
                snapshot.framesPerSecond
            )
            self?.detailLabel.text = "\(snapshot.itemCount) 个动画单元 · \(snapshot.drawCallCount) draw calls/帧 · 单核 = 100%"
        }
        metalView.onAnimationComplete = { [weak self] in
            self?.statsLabel.text = "contentView 动画已结束"
        }
        metalView.onError = { [weak self] message in
            self?.showError(title: "排版失败", message: message)
        }
        if let error = metalView.initializationError {
            showError(title: "Metal 初始化失败", message: error)
        }
        startStreaming()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        metalView.layoutItemsIfNeeded()
    }

    private func startStreaming() {
        streamingWorkItem?.cancel()
        standaloneIndicator.stopAnimating()
        inlineSpinnerIndicator.stopAnimating()
        guard streamingBatches.count > 1 else { return }
        metalView.items = streamingBatches[0]
        let remaining = streamingBatches.dropFirst().flatMap { $0 }
        let workItem = DispatchWorkItem { [weak self] in
            self?.metalView.append(items: remaining)
        }
        streamingWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    private func makeBadge(title: String, color: UIColor) -> UIView {
        let badge = UIView(frame: CGRect(x: 0, y: 0, width: 70, height: 20))
        badge.backgroundColor = color
        badge.layer.cornerRadius = 9
        badge.layer.borderWidth = 1
        badge.layer.borderColor = UIColor.white.withAlphaComponent(0.7).cgColor

        let label = UILabel()
        label.text = title
        label.font = .monospacedSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .white
        label.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
        ])
        return badge
    }

    private func makeInlineSpinnerBox(indicator: UIActivityIndicatorView) -> UIView {
        let box = UIView(frame: CGRect(x: 0, y: 0, width: 24, height: 20))
        indicator.color = UIColor(red: 0.84, green: 0.38, blue: 0.16, alpha: 1)
        indicator.hidesWhenStopped = false
        indicator.frame = CGRect(x: 0, y: 0, width: 20, height: 20)
        box.addSubview(indicator)
        return box
    }

    private func makeStandaloneView() -> UIView {
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 260, height: 100))
        container.backgroundColor = UIColor(red: 0.16, green: 0.20, blue: 0.30, alpha: 1)
        container.layer.cornerRadius = 12
        container.layer.shadowColor = UIColor(red: 0.02, green: 0.34, blue: 0.10, alpha: 1).cgColor
        container.layer.shadowOpacity = 0.85
        container.layer.shadowRadius = 16
        container.layer.shadowOffset = CGSize(width: -16, height: 2)
        container.layer.shadowPath = UIBezierPath(
            roundedRect: container.bounds, cornerRadius: container.layer.cornerRadius
        ).cgPath

        let indicator = standaloneIndicator
        indicator.color = .white
        indicator.hidesWhenStopped = false

        let label = UILabel()
        label.text = "原生 View 保留内部动画"
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.textColor = .white

        let stack = UIStackView(arrangedSubviews: [indicator, label])
        stack.axis = .horizontal
        stack.spacing = 10
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12)
        ])
        return container
    }

    private func configureHUD() {
        let container = UIView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = UIColor.black.withAlphaComponent(0.86)
        container.layer.cornerRadius = 12
        view.addSubview(container)

        statsLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        statsLabel.textColor = .white
        statsLabel.text = "进程 CPU  采样中…"
        statsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.textColor = UIColor.white.withAlphaComponent(0.72)
        detailLabel.text = "GPU 位移 + 透明度 + 高斯模糊"

        let replayButton = UIButton(type: .system)
        var configuration = UIButton.Configuration.plain()
        configuration.title = "重新播放"
        configuration.baseForegroundColor = .white
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8)
        replayButton.configuration = configuration
        replayButton.addTarget(self, action: #selector(replay), for: .touchUpInside)

        let textStack = UIStackView(arrangedSubviews: [statsLabel, detailLabel])
        textStack.axis = .vertical
        textStack.spacing = 5
        textStack.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(textStack)
        container.addSubview(replayButton)
        replayButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),
            container.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -10),
            textStack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            textStack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            textStack.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: 10),
            textStack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -10),
            replayButton.leadingAnchor.constraint(greaterThanOrEqualTo: textStack.trailingAnchor, constant: 8),
            replayButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            replayButton.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])
    }

    @objc private func replay() {
        statsLabel.text = "进程 CPU  采样中…"
        startStreaming()
    }

    private func showError(title: String, message: String) {
        statsLabel.text = title
        detailLabel.text = message
    }
}

private enum DemoText {
    /// 第一批包含行内和独立 View，第二批是逐字列出的正文。
    static func streamingBatches(
        inlineViews: [UIView],
        inlineSpinner: UIView,
        inlineIndicator: UIActivityIndicatorView,
        standaloneView: UIView,
        standaloneIndicator: UIActivityIndicatorView
    ) -> [[MetalAnimationItem]] {
        let prefix: [MetalAnimationItem] = [
            .inlineView(inlineViews[0], hSpacing: .init(10)),
            .text("汉"),
            .text("字"),
            .text("与"),
            .text("1"),
            .text("1"),
            .text(" Metal "),
            .text("一起"),
            .text(" Animation"),
            .inlineView(inlineViews[1], hSpacing: .init(9)),
            .standaloneView(standaloneView, alignment: .left, vSpacing: .init(top: 6, bottom: 10), completion: {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    standaloneIndicator.startAnimating()
                }
            }),
            .text("单"),
            .text("词"),
            .inlineView(inlineSpinner, completion: {
                inlineIndicator.startAnimating()
            }),
            .inlineView(inlineViews[2]),
            .text("夹在"),
            .text(" Chinese "),
            .text("和"),
            .text(" UIKit "),
            .text("中间"),
            .text("\n"),

            .text("静"),
            .text("态"),
            .inlineView(inlineViews[3]),
            .text("也能"),
            .text("和"),
            .text(" Text "),
            .text("一起"),
            .text("出现"),
            .text("\n")
        ]

        let bodyItems: [MetalAnimationItem] = [
            .text("外"),
            .text("部"),
            .text("按"),
            .text("汉"),
            .text("字"),
            .text("或"),
            .text("单"),
            .text("词"),
            .text("拆"),
            .text("   "),
            .text("分"),
            .text("文"),
            .text("本"),
            .text("，"),
            .text("内"),
            .text("部"),
            .text("保"),
            .text("持"),
            .text("整"),
            .text(" "),
            .text("段"),
            .text("排"),
            .text("版"),
            .text("，"),
            .text("再"),
            .text("依"),
            .text("次"),
            .text("播"),
            .text("放"),
            .text("入"),
            .text("场"),
            .text("动"),
            .text("画"),
            .text("。"),
            
        ]
        return [prefix, [.end]]
    }
}
