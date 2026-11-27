#if canImport(UIKit)
import UIKit

public protocol CatalogDrawerDelegate: AnyObject {
    func catalogDrawer(_ drawer: CatalogDrawerViewController, didSelectChapterIndex index: Int)
    func catalogDrawer(_ drawer: CatalogDrawerViewController, didSelectBookmark bookmark: Bookmark)
    func catalogDrawer(_ drawer: CatalogDrawerViewController, didDeleteBookmark bookmark: Bookmark)
}

/// Slide-out left drawer showing Book Catalog (TOC) and Bookmarks.
public final class CatalogDrawerViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    public weak var delegate: CatalogDrawerDelegate?

    private let bookTitle: String
    private let chapters: [ChapterMeta]
    private var bookmarks: [Bookmark]
    private let currentChapterIndex: Int
    private let theme: ReaderTheme

    private var isReversedOrder = false
    private var selectedSegment = 0 // 0 = Catalog, 1 = Bookmarks

    private let dimView = UIView()
    private let drawerView = UIView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let sortButton = UIButton(type: .system)
    private let segmentedControl = UISegmentedControl(items: ["目录", "书签"])
    private let separatorView = UIView()
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let emptyLabel = UILabel()

    private var isDrawerShown = false

    public init(
        bookTitle: String,
        chapters: [ChapterMeta],
        bookmarks: [Bookmark],
        currentChapterIndex: Int,
        theme: ReaderTheme
    ) {
        self.bookTitle = bookTitle
        self.chapters = chapters
        self.bookmarks = bookmarks
        self.currentChapterIndex = currentChapterIndex
        self.theme = theme
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        setupViews()
        applyTheme()
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isDrawerShown else { return }
        isDrawerShown = true
        scrollToCurrentChapter()
        UIView.animate(withDuration: 0.26, delay: 0, options: [.curveEaseOut]) {
            self.dimView.alpha = 1
            self.drawerView.frame.origin.x = 0
        }
    }

    private func setupViews() {
        dimView.backgroundColor = UIColor.black.withAlphaComponent(0.38)
        dimView.alpha = 0
        dimView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(dismissDrawer)))
        view.addSubview(dimView)

        drawerView.layer.shadowColor = UIColor.black.cgColor
        drawerView.layer.shadowOpacity = 0.25
        drawerView.layer.shadowRadius = 14
        view.addSubview(drawerView)

        titleLabel.text = bookTitle
        titleLabel.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail
        drawerView.addSubview(titleLabel)

        subtitleLabel.text = "共 \(chapters.count) 章"
        subtitleLabel.font = UIFont.systemFont(ofSize: 12)
        drawerView.addSubview(subtitleLabel)

        sortButton.setTitle("倒序", for: .normal)
        sortButton.titleLabel?.font = UIFont.systemFont(ofSize: 13)
        sortButton.addTarget(self, action: #selector(onToggleSort), for: .touchUpInside)
        drawerView.addSubview(sortButton)

        segmentedControl.selectedSegmentIndex = 0
        segmentedControl.addTarget(self, action: #selector(onSegmentChanged), for: .valueChanged)
        drawerView.addSubview(segmentedControl)

        drawerView.addSubview(separatorView)

        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.tableFooterView = UIView()
        drawerView.addSubview(tableView)

        emptyLabel.text = "暂无书签\n阅读时点击右上角书签图标即可添加"
        emptyLabel.numberOfLines = 2
        emptyLabel.textAlignment = .center
        emptyLabel.font = UIFont.systemFont(ofSize: 14)
        emptyLabel.isHidden = true
        drawerView.addSubview(emptyLabel)
    }

    private func applyTheme() {
        drawerView.backgroundColor = theme.panelBackgroundColor
        titleLabel.textColor = theme.textColor
        subtitleLabel.textColor = theme.secondaryTextColor
        sortButton.setTitleColor(theme.textColor, for: .normal)
        separatorView.backgroundColor = theme.separatorColor
        tableView.separatorColor = theme.separatorColor
        emptyLabel.textColor = theme.secondaryTextColor
        overrideUserInterfaceStyle = theme.isDark ? .dark : .light
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        dimView.frame = view.bounds
        let drawerWidth = min(view.bounds.width * 0.84, 360)
        let xOrigin: CGFloat = isDrawerShown ? 0 : -drawerWidth
        drawerView.frame = CGRect(x: xOrigin, y: 0, width: drawerWidth, height: view.bounds.height)

        let topSafe = view.safeAreaInsets.top
        let pad: CGFloat = 18
        titleLabel.frame = CGRect(x: pad, y: topSafe + 12, width: drawerWidth - pad * 2, height: 24)
        subtitleLabel.frame = CGRect(x: pad, y: titleLabel.frame.maxY + 4, width: drawerWidth - 90, height: 18)
        sortButton.frame = CGRect(x: drawerWidth - pad - 48, y: titleLabel.frame.maxY, width: 48, height: 26)
        segmentedControl.frame = CGRect(x: pad, y: subtitleLabel.frame.maxY + 12, width: drawerWidth - pad * 2, height: 32)
        separatorView.frame = CGRect(x: 0, y: segmentedControl.frame.maxY + 12, width: drawerWidth, height: 0.5)

        let tableY = separatorView.frame.maxY
        tableView.frame = CGRect(x: 0, y: tableY, width: drawerWidth, height: view.bounds.height - tableY)
        emptyLabel.frame = CGRect(x: 24, y: tableY + 80, width: drawerWidth - 48, height: 60)
    }

    private func scrollToCurrentChapter() {
        guard selectedSegment == 0, !chapters.isEmpty else { return }
        let row = isReversedOrder ? (chapters.count - 1 - currentChapterIndex) : currentChapterIndex
        if row >= 0 && row < chapters.count {
            tableView.scrollToRow(at: IndexPath(row: row, section: 0), at: .middle, animated: false)
        }
    }

    @objc private func onToggleSort() {
        isReversedOrder.toggle()
        sortButton.setTitle(isReversedOrder ? "正序" : "倒序", for: .normal)
        tableView.reloadData()
    }

    @objc private func onSegmentChanged() {
        selectedSegment = segmentedControl.selectedSegmentIndex
        sortButton.isHidden = (selectedSegment != 0)
        subtitleLabel.text = selectedSegment == 0 ? "共 \(chapters.count) 章" : "共 \(bookmarks.count) 条书签"
        emptyLabel.isHidden = !(selectedSegment == 1 && bookmarks.isEmpty)
        tableView.reloadData()
    }

    @objc private func dismissDrawer() {
        isDrawerShown = false
        UIView.animate(withDuration: 0.22, delay: 0, options: [.curveEaseIn], animations: {
            self.dimView.alpha = 0
            self.drawerView.frame.origin.x = -self.drawerView.bounds.width
        }) { _ in
            self.dismiss(animated: false)
        }
    }

    // MARK: - UITableViewDataSource & Delegate

    public func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        selectedSegment == 0 ? chapters.count : bookmarks.count
    }

    public func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        selectedSegment == 0 ? 48 : 74
    }

    public func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if selectedSegment == 0 {
            let cell = tableView.dequeueReusableCell(withIdentifier: "ChapterCell")
                ?? UITableViewCell(style: .default, reuseIdentifier: "ChapterCell")
            let chapter = isReversedOrder ? chapters[chapters.count - 1 - indexPath.row] : chapters[indexPath.row]
            cell.backgroundColor = .clear
            cell.textLabel?.text = chapter.title
            cell.textLabel?.font = UIFont.systemFont(ofSize: 14, weight: chapter.index == currentChapterIndex ? .semibold : .regular)
            cell.textLabel?.textColor = chapter.index == currentChapterIndex ? theme.highlightColor : theme.textColor
            cell.accessoryType = chapter.index == currentChapterIndex ? .checkmark : .none
            cell.tintColor = theme.highlightColor
            return cell
        } else {
            let cell = tableView.dequeueReusableCell(withIdentifier: "BookmarkCell")
                ?? UITableViewCell(style: .subtitle, reuseIdentifier: "BookmarkCell")
            let bm = bookmarks[indexPath.row]
            cell.backgroundColor = .clear
            cell.textLabel?.text = bm.chapterTitle
            cell.textLabel?.font = UIFont.systemFont(ofSize: 13, weight: .medium)
            cell.textLabel?.textColor = theme.textColor
            cell.detailTextLabel?.text = bm.snippet
            cell.detailTextLabel?.font = UIFont.systemFont(ofSize: 12)
            cell.detailTextLabel?.textColor = theme.secondaryTextColor
            cell.detailTextLabel?.numberOfLines = 2
            return cell
        }
    }

    public func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if selectedSegment == 0 {
            let chapter = isReversedOrder ? chapters[chapters.count - 1 - indexPath.row] : chapters[indexPath.row]
            delegate?.catalogDrawer(self, didSelectChapterIndex: chapter.index)
        } else {
            let bm = bookmarks[indexPath.row]
            delegate?.catalogDrawer(self, didSelectBookmark: bm)
        }
        dismissDrawer()
    }

    public func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        selectedSegment == 1
    }

    public func tableView(_ tableView: UITableView, commit editingStyle: UITableViewCell.EditingStyle, forRowAt indexPath: IndexPath) {
        guard selectedSegment == 1, editingStyle == .delete else { return }
        let removed = bookmarks.remove(at: indexPath.row)
        tableView.deleteRows(at: [indexPath], with: .automatic)
        subtitleLabel.text = "共 \(bookmarks.count) 条书签"
        emptyLabel.isHidden = !bookmarks.isEmpty
        delegate?.catalogDrawer(self, didDeleteBookmark: removed)
    }
}
#endif
