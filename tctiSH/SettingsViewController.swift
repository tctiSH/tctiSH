//
//  SettingsViewController.swift
//  The in-app settings screen.
//
//  Copyright © 2026 Ara Adkins.
//

import UIKit
import UniformTypeIdentifiers

// MARK: - The shape of a settings screen

/// What the accessory on the right of a row says about it.
private enum RowAccessory {

    /// Nothing. If the row does something when tapped, its title is tinted to
    /// mark it as an action.
    case none

    /// This is the chosen one of a set of options.
    case checkmark

    /// This is one of a set of options, but not the chosen one. It shows
    /// nothing and leaves the title untinted, so the row doesn't read as an
    /// action.
    case unchecked

    /// Tapping pushes another screen.
    case disclosure

    /// Tapping pushes another screen, and what is on it is the current choice.
    ///
    /// For a setting split over two screens: without the tick, which of them
    /// you are actually using can only be worked out by going into each in turn
    /// and looking.
    case selectedDisclosure

    /// For one of a set of options: checked if it's the chosen one.
    static func option(chosen: Bool) -> RowAccessory {
        chosen ? .checkmark : .unchecked
    }
}

/// A value the user types rather than picks.
private struct EditableValue {
    var text: String
    var placeholder: String

    /// Capitalizes for a name a person reads; left alone for a machine name,
    /// such as a disk file.
    var capitalization: UITextAutocapitalizationType = .none

    /// The keyboard for it, such as one with numbers and dots for an address.
    var keyboard: UIKeyboardType = .default

    /// Called on every keystroke, so the setting is never left unsaved.
    var commit: (String) -> Void
}

/// A row in one of the settings lists.
private struct SettingsRow {

    /// Identity, and stable across rebuilds.
    ///
    /// Not a fresh `UUID` per build: the diffable data source would then see
    /// every row replaced on every reload and rebuild its cell, which takes the
    /// keyboard away from a field being typed into.
    var id: String

    var title: String
    var detail: String?
    var symbol: String?

    /// A picture in place of the symbol, drawn untinted.
    var image: UIImage?

    /// The typeface for the title, at the list's text size and following the
    /// system text size, or nil for the list's.
    var titleFont: UIFont?

    var accessory: RowAccessory = .none

    /// Set when the row carries a text field rather than a fixed value.
    var editable: EditableValue?

    /// Set when the row carries a switch.
    var toggle: ToggleValue?

    /// Set when the row is a slider, which then fills it.
    var slider: SliderValue?

    /// Set when the row carries a color well.
    var color: ColorValue?

    /// What tapping does, or nil if the row does nothing.
    var select: (() -> Void)?

    /// Whether what tapping does can't be undone. Turns the row's symbol red,
    /// and its title too if it's an action row.
    var isDestructive = false

    /// What swiping the row from its leading edge does: shares what it stands
    /// for, with the sheet pointing at the view given on iPad. Nil if it can't
    /// be.
    var share: ((UIView) -> Void)?

    /// What swiping the row away does, or nil if it can't be.
    var delete: (() -> Void)?
}

/// A switch on a row.
private struct ToggleValue {
    var isOn: Bool

    /// Grayed out when false, for a switch that only means something while
    /// another one is on.
    var isEnabled = true

    var commit: (Bool) -> Void
}

/// A color, picked from a well that opens the system's color picker.
private struct ColorValue {
    var color: UIColor

    /// Called as the color changes in the picker, so it can be shown as it's
    /// chosen.
    var commit: (UIColor) -> Void
}

/// A slider, which stops only at the steps between its ends.
private struct SliderValue {
    var value: Float
    var range: ClosedRange<Float>
    var step: Float

    /// How a value is shown beside the title.
    var label: (Float) -> String

    /// Called as the slider reaches each step, so the setting is never left
    /// unsaved.
    var commit: (Float) -> Void
}

/// A group of rows, with the prose that explains them.
private struct SettingsSection {
    var header: String?
    var footer: String?
    var rows: [SettingsRow]
}

/// One choice on an option screen.
private struct SettingsOption<Value: Equatable> {
    var title: String
    var value: Value
}

/// A text field that asks to be a fixed width.
///
/// A cell accessory sizes its custom view from that view's intrinsic content
/// size, and a text field's is whatever its text happens to measure -- so an
/// empty one would collapse to nothing and a long value would crowd out the
/// title beside it. Overriding the width is how to say "this wide, whatever is
/// in you", given that the constraint route is closed: accessories require
/// `translatesAutoresizingMaskIntoConstraints` to remain enabled, and raise an
/// `NSInternalInconsistencyException` if it doesn't.
private final class FixedWidthTextField: UITextField {

    /// The widths it's given: wider where the list has the room, as on an iPad.
    static let narrowWidth: CGFloat = 150
    static let wideWidth: CGFloat = 240

    var width: CGFloat = narrowWidth {
        didSet {
            frame.size.width = width
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: width, height: super.intrinsicContentSize.height)
    }
}

/// The settings sheet's navigation controller, which says when the sheet comes
/// and when it has gone.
///
/// Here rather than on the root screen, because the sheet can be swiped away
/// from a screen pushed over the root, and the root then has no
/// `viewDidDisappear` to notice it by: it disappeared at the push.
private final class SettingsNavigationController: UINavigationController {
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        if isBeingPresented {
            NotificationCenter.default.post(name: SettingsViewController.willOpen, object: nil)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)

        if isBeingDismissed {
            NotificationCenter.default.post(name: SettingsViewController.didClose, object: nil)
        }
    }
}

/// How far above the middle of its box the part of a symbol the eye goes to is,
/// as a fraction of its height, for the few whose drawing sits off the middle:
/// the pencil rises out of the rectangle's corner, and the arrow comes down
/// into the tray from above. `SettingsCell` lifts these by that much.
private let opticalLifts: [String: CGFloat] = [
    "rectangle.and.pencil.and.ellipsis": 0.131,
    "square.and.arrow.down": 0.13,
]

/// A list row's cell that can draw over its symbol: a picture in its place,
/// such as a theme's swatch, or the symbol lifted, for one in `opticalLifts`.
/// The row keeps a cleared symbol so that its title lines up with the others':
/// a list gives every symbol the same room, but any other image only its width.
///
/// The overlay is in the content view, which a swipe moves along with the row.
private final class SettingsCell: UICollectionViewListCell {

    enum Overlay {
        /// Drawn centered where the symbol is.
        case picture(UIImage)

        /// The symbol, lifted by that fraction of its height, in the color
        /// given, or the tint if nil.
        case lifted(CGFloat, color: UIColor?)
    }

    var overlay: Overlay? {
        didSet { setNeedsLayout() }
    }

    private let overlayView = UIImageView()

    override func layoutSubviews() {
        super.layoutSubviews()
        contentView.layoutIfNeeded()

        guard let overlay, let symbol = Self.imageView(in: contentView) else {
            overlayView.isHidden = true
            return
        }
        if overlayView.superview !== contentView {
            contentView.addSubview(overlayView)
        }
        overlayView.isHidden = false

        let place = contentView.convert(symbol.bounds, from: symbol)
        switch overlay {
        case .picture(let picture):
            overlayView.image = picture
            overlayView.preferredSymbolConfiguration = nil
            overlayView.tintColor = nil
            overlayView.frame = CGRect(
                x: place.midX - picture.size.width / 2, y: place.midY - picture.size.height / 2,
                width: picture.size.width, height: picture.size.height)
        case .lifted(let lift, let color):
            // The list's drawing of the symbol, at its size, in the color the row would be.
            overlayView.image = symbol.image
            overlayView.preferredSymbolConfiguration = symbol.preferredSymbolConfiguration
            overlayView.contentMode = symbol.contentMode
            overlayView.tintColor = color
            overlayView.frame = place.offsetBy(dx: 0, dy: -lift * place.height)
        }
    }

    /// The image view the list draws the row's symbol in.
    private static func imageView(in view: UIView) -> UIImageView? {
        for subview in view.subviews {
            if let image = subview as? UIImageView {
                return image
            }
            if let image = imageView(in: subview) {
                return image
            }
        }
        return nil
    }
}

/// The list plumbing, so each screen below is content only.
///
/// Internal rather than private only because `SettingsViewController` inherits
/// from it and has to be reachable from `ViewController`; a subclass cannot be
/// more visible than its superclass. Nothing outside this file should build
/// one.
///
/// A collection-view list rather than a `UITableView`: it is the current idiom
/// for this kind of screen, `UIListContentConfiguration` replaces the
/// long-deprecated `textLabel`/`detailTextLabel` pair, and standard list cells
/// pick up the system's current appearance without this file having an opinion
/// about how they should look.
class SettingsListViewController: UIViewController, UICollectionViewDelegate {

    /// Rebuilt on every appearance, so a screen always reflects what the one
    /// pushed on top of it did.
    fileprivate var sections: [SettingsSection] = []

    private var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!

    /// Every row currently on screen, so the cell registration and the delegate
    /// can find one without walking `sections`.
    private var rowsById: [String: SettingsRow] = [:]

    /// The text fields, kept across rebuilds so editing survives a reload.
    private var fields: [String: FixedWidthTextField] = [:]

    /// The switches, kept for the same reason: a fresh one mid-gesture would
    /// snap back under the finger moving it.
    private var switches: [String: UISwitch] = [:]

    /// The color wells, kept for the same reason: a fresh one would close the
    /// picker it had open.
    private var wells: [String: UIColorWell] = [:]

    /// The sliders, kept for the same reason.
    private var sliders: [String: SliderAccessory] = [:]

    /// From this width, a slider goes on the same line as its title, at the
    /// width given; below it, beneath. Stretched across a wide iPad sheet, a
    /// slider would be a long way from its title and far longer than it needs.
    private static let sliderInlineWidth: CGFloat = 520

    /// Whether the list was last built wide enough for sliders on one line.
    private var builtWide: Bool?

    /// What this screen is following, to stop following when it goes: block
    /// observers stay registered until they're removed, whatever happens to
    /// whoever added them, and a screen opened again and again would leave one
    /// of each behind every time.
    fileprivate var observers: [NSObjectProtocol] = []

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    private var isWide: Bool {
        collectionView.bounds.width >= Self.sliderInlineWidth
    }

    /// Fills in `sections`. Overridden by every subclass.
    fileprivate func buildSections() -> [SettingsSection] { [] }

    /// A view kept above the list rather than scrolling with it, such as a
    /// preview of what the rows below change. None unless overridden.
    fileprivate func makePinnedHeader() -> UIView? { nil }

    /// `view` as a pinned header, inset to line up with the list's rows.
    fileprivate func insetPinnedHeader(_ view: UIView) -> UIView {
        let container = UIView()
        container.backgroundColor = .systemGroupedBackground
        container.preservesSuperviewLayoutMargins = true

        view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            view.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -4),
            view.leadingAnchor.constraint(equalTo: container.layoutMarginsGuide.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: container.layoutMarginsGuide.trailingAnchor),
        ])
        return container
    }

    // MARK: Setup

    override func viewDidLoad() {
        super.viewDidLoad()

        collectionView = UICollectionView(frame: .zero, collectionViewLayout: makeLayout())
        collectionView.delegate = self
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)

        var top = view.topAnchor
        if let header = makePinnedHeader() {
            // The list's background, which the header sits on.
            view.backgroundColor = .systemGroupedBackground
            header.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(header)
            NSLayoutConstraint.activate([
                header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            ])
            top = header.bottomAnchor
        }

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: top),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        makeDataSource()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    /// Builds the layout.
    ///
    /// Per-section rather than one configuration for the whole list, because
    /// `headerMode`/`footerMode` are properties of a section: asking for
    /// supplementary views list-wide would reserve space above every group.
    private func makeLayout() -> UICollectionViewLayout {
        UICollectionViewCompositionalLayout { [weak self] index, environment in
            var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)

            let section = self?.sections[safe: index]
            configuration.headerMode = section?.header == nil ? .none : .supplementary
            configuration.footerMode = section?.footer == nil ? .none : .supplementary

            configuration.trailingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                guard let self, let id = dataSource.itemIdentifier(for: indexPath),
                    let delete = rowsById[id]?.delete
                else { return nil }

                // The swipe closes first, as deleting may reload the list or ask first.
                let action = UIContextualAction(style: .destructive, title: "Delete") {
                    _, _, done in
                    done(true)
                    delete()
                }
                return UISwipeActionsConfiguration(actions: [action])
            }

            configuration.leadingSwipeActionsConfigurationProvider = { [weak self] indexPath in
                guard let self, let id = dataSource.itemIdentifier(for: indexPath),
                    let share = rowsById[id]?.share
                else { return nil }

                let action = UIContextualAction(style: .normal, title: "Share") {
                    [weak self] _, _, done in
                    done(true)
                    // Looked up again, as another window may have reloaded the list since.
                    guard let self, let indexPath = dataSource.indexPath(for: id),
                        let cell = collectionView.cellForItem(at: indexPath)
                    else { return }
                    share(cell)
                }
                action.image = UIImage(systemName: "square.and.arrow.up")
                action.backgroundColor = .systemBlue
                // A full swipe deletes on the other side; here, it would open a sheet by surprise.
                let actions = UISwipeActionsConfiguration(actions: [action])
                actions.performsFirstActionWithFullSwipe = false
                return actions
            }

            return NSCollectionLayoutSection.list(
                using: configuration, layoutEnvironment: environment)
        }
    }

    private func makeDataSource() {
        let cell = UICollectionView.CellRegistration<SettingsCell, String> {
            [weak self] cell, _, id in
            guard let self, let row = rowsById[id] else { return }
            cell.overlay = nil

            // With room, a row like the rest, the slider and its value on the end as switches are;
            // without, the slider beneath.
            if let slider = row.slider {
                if isWide {
                    var content = UIListContentConfiguration.valueCell()
                    content.text = row.title
                    content.image = row.symbol.flatMap { UIImage(systemName: $0) }
                    content.imageProperties.tintColor = .tintColor
                    cell.contentConfiguration = content

                    let accessory = self.slider(for: id, slider)
                    accessory.configure(slider)

                    // Its width, kept: left to the standard width an accessory is given, it was
                    // centered in that and ran off the end of the row.
                    cell.accessories = [
                        .customView(
                            configuration: .init(
                                customView: accessory, placement: .trailing(),
                                reservedLayoutWidth: .custom(accessory.intrinsicContentSize.width),
                                maintainsFixedSize: true))
                    ]
                } else {
                    cell.contentConfiguration = SliderContentConfiguration(
                        title: row.title, symbol: row.symbol, slider: slider,
                        margins: Self.listMargins(of: cell))
                    cell.accessories = []
                }
                return
            }

            var content = UIListContentConfiguration.valueCell()
            content.text = row.title
            content.secondaryText = row.detail

            if let font = row.titleFont {
                // Sized from body text at the default system text size, 17 points, then scaled. The
                // list's font is already scaled for the current size, and scaling that again would
                // count it twice.
                content.textProperties.font = UIFontMetrics(forTextStyle: .body).scaledFont(
                    for: font.withSize(17))
                content.textProperties.adjustsFontForContentSizeCategory = true
            }

            let color: UIColor? = row.isDestructive ? .systemRed : nil
            content.image = row.symbol.flatMap { UIImage(systemName: $0) }
            content.imageProperties.tintColor = color ?? .tintColor

            if let picture = row.image {
                // A symbol's room, kept clear for the picture.
                content.image = UIImage(systemName: "square")
                content.imageProperties.tintColor = .clear
                cell.overlay = .picture(picture)
            } else if let symbol = row.symbol, let lift = opticalLifts[symbol] {
                content.imageProperties.tintColor = .clear
                cell.overlay = .lifted(lift, color: color)
            }

            // A row that does something when tapped, with nothing else to say so -- no arrow, no
            // switch, no field -- reads as a label otherwise. Tinted like a button, as the system's
            // action rows are.
            if row.select != nil, row.accessory == .none, row.toggle == nil, row.editable == nil {
                content.textProperties.color = row.isDestructive ? .systemRed : .tintColor
            }

            cell.contentConfiguration = content

            if let toggle = row.toggle {
                let control = self.control(for: id, toggle: toggle)
                control.isOn = toggle.isOn
                control.isEnabled = toggle.isEnabled

                cell.accessories = [
                    .customView(configuration: .init(customView: control, placement: .trailing()))
                ]
                return
            }

            if let color = row.color {
                let well = well(for: id, title: row.title)
                // By their Display P3 components: the same color in two color spaces compares as
                // different, and resetting it would jump the picker under the finger.
                if !Accent.same(well.selectedColor, color.color) {
                    well.selectedColor = color.color
                }
                cell.accessories = [
                    .customView(
                        configuration: .init(
                            customView: well, placement: .trailing(),
                            reservedLayoutWidth: .custom(well.frame.width), maintainsFixedSize: true
                        ))
                ]
                return
            }

            if let editable = row.editable {
                let field = field(for: id, editable: editable)
                field.text = editable.text
                field.placeholder = editable.placeholder
                field.width =
                    isWide ? FixedWidthTextField.wideWidth : FixedWidthTextField.narrowWidth

                // Its width, kept: left to the standard width an accessory is given, it was
                // centered in that and ran off the end of the row.
                cell.accessories = [
                    .customView(
                        configuration: .init(
                            customView: field, placement: .trailing(),
                            reservedLayoutWidth: .custom(field.width), maintainsFixedSize: true))
                ]
                return
            }

            switch row.accessory {
            case .none, .unchecked: cell.accessories = []
            case .checkmark: cell.accessories = [.checkmark()]
            case .disclosure: cell.accessories = [.disclosureIndicator()]
            case .selectedDisclosure:
                cell.accessories = [.disclosureIndicator(), .checkmark()]
            }
        }

        let header = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionHeader
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.header()
            content.text = self?.sections[safe: indexPath.section]?.header
            view.contentConfiguration = content
        }

        let footer = UICollectionView.SupplementaryRegistration<UICollectionViewListCell>(
            elementKind: UICollectionView.elementKindSectionFooter
        ) { [weak self] view, _, indexPath in
            var content = UIListContentConfiguration.footer()
            content.text = self?.sections[safe: indexPath.section]?.footer
            view.contentConfiguration = content
        }

        dataSource = UICollectionViewDiffableDataSource<Int, String>(
            collectionView: collectionView
        ) { collectionView, indexPath, id in
            collectionView.dequeueConfiguredReusableCell(using: cell, for: indexPath, item: id)
        }

        dataSource.supplementaryViewProvider = { collectionView, kind, indexPath in
            let registration = kind == UICollectionView.elementKindSectionHeader ? header : footer
            return collectionView.dequeueConfiguredReusableSupplementary(
                using: registration, for: indexPath)
        }
    }

    /// The text field for a row, made once and then kept.
    private func field(for id: String, editable: EditableValue) -> FixedWidthTextField {
        if let existing = fields[id] { return existing }

        let field = FixedWidthTextField()
        field.borderStyle = .none
        field.textAlignment = .right
        field.textColor = .secondaryLabel
        field.clearButtonMode = .whileEditing
        field.returnKeyType = .done

        // Mostly machine names -- a disk file, a snapshot tag, a command -- so the keyboard should
        // not be trying to be helpful about them. Smart dashes would turn `--login` into `—login`,
        // and smart quotes would break a command's quoting.
        field.autocorrectionType = .no
        field.autocapitalizationType = editable.capitalization
        field.keyboardType = editable.keyboard
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no

        // Sized by its frame and its intrinsic width, *not* by a constraint. Cell accessories
        // require `translatesAutoresizingMaskIntoConstraints` to stay on -- they throw outright if
        // it doesn't -- so the constraint route is closed off here.
        field.frame = CGRect(x: 0, y: 0, width: field.width, height: 32)

        // On every keystroke rather than when editing ends: there is no Save button here, and a
        // sheet dismissed mid-edit would otherwise quietly discard what had been typed.
        field.addAction(
            UIAction { [weak self, weak field] _ in
                guard let text = field?.text else { return }
                self?.rowsById[id]?.editable?.commit(text)
            }, for: .editingChanged)

        field.addAction(
            UIAction { [weak field] _ in field?.resignFirstResponder() },
            for: .editingDidEndOnExit)

        fields[id] = field
        return field
    }

    /// The switch for a row, made once and then kept.
    ///
    /// No sizing to arrange, unlike the text fields: a `UISwitch` has an
    /// intrinsic size and leaves `translatesAutoresizingMaskIntoConstraints`
    /// alone, which is what cell accessories insist on.
    private func control(for id: String, toggle: ToggleValue) -> UISwitch {
        if let existing = switches[id] { return existing }

        let control = UISwitch()
        control.addAction(
            UIAction { [weak self, weak control] _ in
                guard let isOn = control?.isOn else { return }
                self?.rowsById[id]?.toggle?.commit(isOn)
            }, for: .valueChanged)

        switches[id] = control
        return control
    }

    /// The color well for a row, made once and then kept.
    private func well(for id: String, title: String) -> UIColorWell {
        if let existing = wells[id] { return existing }

        let well = UIColorWell(frame: CGRect(x: 0, y: 0, width: 32, height: 32))
        well.title = title
        well.supportsAlpha = false
        well.addAction(
            UIAction { [weak self, weak well] _ in
                guard let color = well?.selectedColor else { return }
                self?.rowsById[id]?.color?.commit(color)
            }, for: .valueChanged)

        wells[id] = well
        return well
    }

    /// The margins a list row's content keeps: the cell's at the sides, which
    /// its icon starts from and its accessories end at, and the list's usual
    /// above and below.
    private static func listMargins(of cell: UICollectionViewListCell) -> NSDirectionalEdgeInsets {
        let vertical = cell.defaultContentConfiguration().directionalLayoutMargins
        return NSDirectionalEdgeInsets(
            top: vertical.top, leading: cell.directionalLayoutMargins.leading,
            bottom: vertical.bottom, trailing: cell.directionalLayoutMargins.trailing)
    }

    /// The slider for a row on one line, made once and then kept.
    private func slider(for id: String, _ slider: SliderValue) -> SliderAccessory {
        if let existing = sliders[id] { return existing }

        let accessory = SliderAccessory(slider: slider)
        accessory.onStep = { [weak self] value in self?.slid(id, to: value) }

        sliders[id] = accessory
        return accessory
    }

    /// Saves a slider's new step.
    private func slid(_ id: String, to value: Float) {
        guard var slider = rowsById[id]?.slider else { return }
        slider.value = value
        slider.commit(value)
        rowsById[id]?.slider = slider
    }

    /// Rebuilds the rows when the list crosses the width at which sliders
    /// change layout, as rotating or resizing the sheet can.
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        if builtWide != nil, builtWide != isWide {
            reload()
        }
    }

    // MARK: Content

    fileprivate func reload() {
        builtWide = isWide
        let previous = sections
        sections = buildSections()

        rowsById = [:]
        for section in sections {
            for row in section.rows {
                rowsById[row.id] = row
            }
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        for (index, section) in sections.enumerated() {
            snapshot.appendSections([index])
            snapshot.appendItems(section.rows.map(\.id), toSection: index)
        }

        // Rows that already exist are reconfigured rather than left as they were, so their content
        // catches up: a checkmark that moved, a value chosen on the screen above. A row being typed
        // into is skipped, because reconfiguring rebuilds its accessories and that would take the
        // keyboard away mid-word.
        //
        // Headers and footers aren't reconfigured with the rows, so a section whose header or
        // footer has changed is reloaded instead, rows and all.
        let changed = sections.indices.filter { index in
            guard let before = previous[safe: index] else { return false }
            return before.header != sections[index].header
                || before.footer != sections[index].footer
        }
        let reloaded = Set(changed.flatMap { snapshot.itemIdentifiers(inSection: $0) })
        let existing = Set(dataSource.snapshot().itemIdentifiers)
        let refresh = snapshot.itemIdentifiers.filter {
            existing.contains($0) && !reloaded.contains($0) && fields[$0]?.isFirstResponder != true
        }
        if !refresh.isEmpty {
            snapshot.reconfigureItems(refresh)
        }
        if !changed.isEmpty {
            snapshot.reloadSections(changed)
        }

        dataSource.apply(snapshot, animatingDifferences: false)
    }

    // MARK: Selection

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: true)

        guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
        rowsById[id]?.select?()
    }

    func collectionView(
        _ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath
    ) -> Bool {
        guard let id = dataSource.itemIdentifier(for: indexPath) else { return false }
        return rowsById[id]?.select != nil
    }

    /// Reloads the list when a theme is chosen, added or deleted, as in another
    /// window. Only while on screen, since it reloads anyway when it reappears,
    /// and the editor saves on every move of a color well.
    fileprivate func reloadOnThemeChanges() {
        observers.append(
            NotificationCenter.default.addObserver(
                forName: TerminalThemes.didChange, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, viewIfLoaded?.window != nil else { return }
                reload()
            })
    }

    /// Reloads the list when the terminal font, its default size or its
    /// ligatures change, as in another window. Only while on screen, since it
    /// reloads anyway when it reappears. Other settings are ignored: they
    /// change often.
    fileprivate func reloadOnFontChanges() {
        /// The terminal font settings at one moment, compared with a later
        /// reading to tell when they change.
        struct FontSettings: Equatable {
            let name = AppSetting.terminalFont.string
            let defaultSize = AppSetting.fontSize.integer
            let ligatures = AppSetting.terminalLigatures.bool
        }

        var shown = FontSettings()
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UserDefaults.didChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                let now = FontSettings()
                guard now != shown else { return }
                // Kept current while hidden too, since reappearing reloads anyway.
                shown = now
                guard let self, viewIfLoaded?.window != nil else { return }
                reload()
            })
    }

    /// Scrolls to the row `id` and flashes its highlight, to show where
    /// something picked out elsewhere on the screen is set.
    fileprivate func reveal(_ id: String) {
        guard let indexPath = dataSource.indexPath(for: id) else { return }
        collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: true)

        // Once the scroll has brought it on screen, the highlight comes on, then fades. The row is
        // looked up again each time, as another window may have reloaded the list since.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, let indexPath = dataSource.indexPath(for: id) else { return }
            collectionView.selectItem(at: indexPath, animated: false, scrollPosition: [])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, let indexPath = dataSource.indexPath(for: id) else { return }
                collectionView.deselectItem(at: indexPath, animated: true)
            }
        }
    }

    // MARK: Navigation helpers

    fileprivate func push(_ controller: UIViewController) {
        navigationController?.pushViewController(controller, animated: true)
    }

    /// Whether this is one of the sheet's pages, rather than a screen for
    /// choosing a single setting's value.
    fileprivate var isPage: Bool { false }

    /// Returns to the page the setting being chosen lives on.
    ///
    /// Used once a value has actually been chosen. Popping a single level would
    /// land someone back on the list they just came through, which invites them
    /// to make the same choice again; the page is where they can see what it
    /// came to.
    fileprivate func popToPage() {
        guard let navigation = navigationController,
            let page = navigation.viewControllers.last(where: {
                $0 !== self && ($0 as? SettingsListViewController)?.isPage == true
            })
        else {
            return
        }

        navigation.popToViewController(page, animated: true)
    }
}

extension Array {
    /// The element at `index`, or nil if there isn't one.
    ///
    /// The layout's section provider can be asked about a section that the
    /// snapshot no longer has, during the window between `sections` changing
    /// and the apply landing.
    fileprivate subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

// MARK: - A slider row

/// A slider that stops only on its steps: on the tick marks iOS 26 draws for
/// them, or before iOS 26, snapped there by hand, with a click as it reaches
/// each.
private final class DetentSlider: UISlider {

    /// Called once each time a new step is reached.
    var onStep: (Float) -> Void = { _ in }

    private var step: Float = 1
    private var lastStep: Float?
    private let detents = UISelectionFeedbackGenerator()

    init() {
        super.init(frame: .zero)
        addAction(UIAction { [weak self] _ in self?.slid() }, for: .valueChanged)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these sliders are built in code")
    }

    func configure(_ slider: SliderValue) {
        minimumValue = slider.range.lowerBound
        maximumValue = slider.range.upperBound
        step = slider.step

        if #available(iOS 26.0, *) {
            let steps = Int(((maximumValue - minimumValue) / step).rounded())
            trackConfiguration = .init(numberOfTicks: steps + 1)
        }

        // Not while it's being dragged, which a reload mid-drag would otherwise snatch back.
        if !isTracking {
            value = slider.value
        }
        lastStep = snapped(slider.value)
    }

    private func snapped(_ raw: Float) -> Float {
        minimumValue + ((raw - minimumValue) / step).rounded() * step
    }

    private func slid() {
        let reached = snapped(value)
        if value != reached {
            value = reached
        }

        guard reached != lastStep else { return }
        lastStep = reached

        if #unavailable(iOS 26.0) {
            detents.selectionChanged()
        }
        onStep(reached)
    }
}

/// A slider with its value before it: a row's accessory, where there's room for
/// the slider on the row's line.
///
/// The value is shown here rather than as the row's, so that reaching a step
/// only changes this label. Changing the row's content to show it lays the
/// whole row out again, slider and all, under the finger.
private final class SliderAccessory: UIView {

    static let sliderWidth: CGFloat = 240
    private static let spacing: CGFloat = 12
    private static let height: CGFloat = 31

    let control = DetentSlider()
    private let value = UILabel()
    private let valueWidth: CGFloat
    private var label: (Float) -> String

    /// Called once each time a new step is reached.
    var onStep: (Float) -> Void = { _ in }

    init(slider: SliderValue) {
        label = slider.label

        // Figures all the same width, so the value doesn't shuffle as it changes.
        let body = UIFont.preferredFont(forTextStyle: .body)
        let font = UIFont.monospacedDigitSystemFont(ofSize: body.pointSize, weight: .regular)

        // As wide as the widest value it's asked to show, by a label's measure: the strings
        // measured on their own came out narrower than a label draws them, and it cut the value
        // short.
        let measure = UILabel()
        measure.font = font
        let steps = Int(
            ((slider.range.upperBound - slider.range.lowerBound) / slider.step).rounded())
        valueWidth =
            (0...steps)
            .map { step -> CGFloat in
                measure.text = slider.label(slider.range.lowerBound + Float(step) * slider.step)
                return ceil(measure.intrinsicContentSize.width)
            }
            .max() ?? 0

        value.font = font
        value.textColor = .secondaryLabel
        value.textAlignment = .right

        super.init(frame: .zero)
        frame.size = intrinsicContentSize

        addSubview(control)
        addSubview(value)
        control.onStep = { [weak self] reached in
            guard let self else { return }
            value.text = label(reached)
            onStep(reached)
        }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these sliders are built in code")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.sliderWidth + Self.spacing + valueWidth, height: Self.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        value.frame = CGRect(x: 0, y: 0, width: valueWidth, height: bounds.height)
        control.frame = CGRect(
            x: valueWidth + Self.spacing, y: 0, width: Self.sliderWidth, height: bounds.height)
    }

    func configure(_ slider: SliderValue) {
        label = slider.label
        control.configure(slider)
        value.text = slider.label(slider.value)
    }
}

/// A slider row where there isn't room for the slider on the same line: the
/// title and value as any value row has them, with the slider beneath.
private struct SliderContentConfiguration: UIContentConfiguration {
    var title: String
    var symbol: String?
    var slider: SliderValue

    /// The margins the list gives its rows. A list sets them on the rows whose
    /// content it knows how to lay out, which a heading nested in this one
    /// isn't; without them, it sat to the left of the rows around it and ran
    /// past them on the right.
    var margins: NSDirectionalEdgeInsets

    func makeContentView() -> any UIView & UIContentView {
        SliderContentView(configuration: self)
    }

    func updated(for state: any UIConfigurationState) -> SliderContentConfiguration { self }
}

/// The heading is the system's value row, so its icon, title and value sit
/// exactly where the rows above and below have theirs, and the slider beneath
/// it runs from the title to the value's far edge.
private final class SliderContentView: UIView, UIContentView {

    private let heading = UIListContentView(configuration: .valueCell())
    private let control = DetentSlider()

    private var current: SliderContentConfiguration

    var configuration: any UIContentConfiguration {
        get { current }
        set {
            guard let new = newValue as? SliderContentConfiguration else { return }
            current = new
            apply()
        }
    }

    init(configuration: SliderContentConfiguration) {
        current = configuration
        super.init(frame: .zero)

        heading.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        addSubview(heading)
        addSubview(control)

        control.onStep = { [weak self] value in
            guard let self else { return }
            current.slider.value = value
            current.slider.commit(value)
            showValue()
        }

        // The heading's text and value have to be there for their layout guides to be.
        apply()

        var constraints = [
            heading.topAnchor.constraint(equalTo: topAnchor),
            heading.leadingAnchor.constraint(equalTo: leadingAnchor),
            heading.trailingAnchor.constraint(equalTo: trailingAnchor),
            control.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: -6),
            control.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ]
        if let text = heading.textLayoutGuide, let value = heading.secondaryTextLayoutGuide {
            constraints += [
                control.leadingAnchor.constraint(equalTo: text.leadingAnchor),
                control.trailingAnchor.constraint(equalTo: value.trailingAnchor),
            ]
        } else {
            constraints += [
                control.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
                control.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            ]
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these rows are built in code")
    }

    private func apply() {
        showValue()
        control.configure(current.slider)
    }

    private func showValue() {
        var content = UIListContentConfiguration.valueCell()
        content.text = current.title
        content.secondaryText = current.slider.label(current.slider.value)
        content.image = current.symbol.flatMap { UIImage(systemName: $0) }
        content.imageProperties.tintColor = .tintColor
        content.directionalLayoutMargins = current.margins
        heading.configuration = content
    }
}

// MARK: - A screen that picks one of a fixed list

/// The screen behind every setting that is a choice from a fixed list.
private final class OptionListViewController<Value: Equatable>: SettingsListViewController {

    private let screenTitle: String
    private let footer: String?
    private let options: [SettingsOption<Value>]
    private let selected: () -> Value
    private let choose: (Value) -> Void

    init(
        title: String,
        footer: String? = nil,
        options: [SettingsOption<Value>],
        selected: @escaping () -> Value,
        choose: @escaping (Value) -> Void
    ) {
        self.screenTitle = title
        self.footer = footer
        self.options = options
        self.selected = selected
        self.choose = choose

        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these screens are built in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = screenTitle
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let current = selected()

        return [
            SettingsSection(
                header: nil,
                footer: footer,
                rows: options.enumerated().map { index, option in
                    SettingsRow(
                        id: "option-\(index)",
                        title: option.title,
                        accessory: .option(chosen: option.value == current),
                        select: { [weak self] in
                            self?.choose(option.value)
                            self?.popToPage()
                        })
                })
        ]
    }
}

// MARK: - Root

/// The settings sheet's first screen.
///
/// Everything the app lets the user change is here, with only the OS-level
/// settings living within the app's portion of the settings app.
final class SettingsViewController: SettingsListViewController,
    UIAdaptivePresentationControllerDelegate, UIGestureRecognizerDelegate
{

    /// The settings whose changes cost something, as they were on entry.
    ///
    /// Captured so the warning on the way out is about what actually changed,
    /// rather than firing on every dismissal.
    private struct Entry {
        let memory = VmMemory.selected
        let codeCache = CodeCache.bootSignature
        let diskName = AppSetting.diskName.string
        let resumeBehavior = AppSetting.resumeBehavior.string
        let bootSnapshot = AppSetting.bootSnapshot.string
    }

    private let onEntry = Entry()

    /// Whether three taps on the title have brought up the debug tools.
    ///
    /// For the life of the process rather than saved: they're for testing
    /// tctiSH, and shouldn't still be sitting there the next time someone opens
    /// Settings for the usual reasons.
    private static var debugToolsRevealed = false

    fileprivate override var isPage: Bool { true }

    /// A screen within the sheet to open straight onto.
    enum Destination {
        case pinnedKeys
        case storage

        /// The JIT page under Network: Direct Connect and the loopback.
        case networkJit

        /// The editor for one of the user's themes.
        case theme(TerminalTheme)
    }

    /// Puts the settings sheet up over whatever is on screen, open at
    /// `destination` if there is one. The pages on the way to it are put
    /// beneath it, so that Back goes where it would have.
    static func present(from presenter: UIViewController, showing destination: Destination? = nil) {
        let navigation = SettingsNavigationController(rootViewController: SettingsViewController())
        navigation.navigationBar.prefersLargeTitles = true

        switch destination {
        case .pinnedKeys:
            navigation.pushViewController(KeyboardSettingsViewController(), animated: false)
            navigation.pushViewController(PinnedKeysViewController(), animated: false)
        case .storage:
            navigation.pushViewController(StorageSettingsViewController(), animated: false)
        case .networkJit:
            navigation.pushViewController(NetworkSettingsViewController(), animated: false)
            navigation.pushViewController(JitNetworkSettingsViewController(), animated: false)
        case .theme(let theme):
            navigation.pushViewController(AppearanceSettingsViewController(), animated: false)
            navigation.pushViewController(ThemeEditorViewController(theme: theme), animated: false)
        case nil:
            break
        }

        // A sheet rather than a full-screen presentation: the terminal stays visible behind it,
        // which matters because the numbers being chosen here are about the thing running in it.
        navigation.modalPresentationStyle = .formSheet
        navigation.sheetPresentationController?.prefersGrabberVisible = true

        // The grabber invites a swipe, and a swipe is a dismissal like any other -- so the warning
        // has to be reachable from it as well as from Done. Set on the navigation controller's
        // presentation because that is what the gesture acts on; the delegate is held weakly, and
        // the root outlives the sheet.
        let root = navigation.viewControllers.first as? SettingsViewController
        navigation.presentationController?.delegate = root

        presenter.present(navigation, animated: true)
    }

    /// Adds the theme in a file opened from outside tctiSH, as from Files or
    /// AirDrop, and shows it in Settings: in the sheet if it's open, or in a
    /// new one if nothing else is up over the terminal. Otherwise, says where
    /// it went.
    static func openTheme(at url: URL, inPlace: Bool, from root: UIViewController) {
        var top = root
        while let presented = top.presentedViewController {
            top = presented
        }

        // A file opened in place needs its security scope to be read. One that isn't is a copy in
        // Documents/Inbox, which can go once read.
        let scoped = url.startAccessingSecurityScopedResource()
        let imported = top.importTheme(from: url)
        if scoped { url.stopAccessingSecurityScopedResource() }
        if !inPlace { try? FileManager.default.removeItem(at: url) }
        guard let theme = imported else { return }

        if let sheet = top as? SettingsNavigationController {
            sheet.pushViewController(ThemeEditorViewController(theme: theme), animated: true)
        } else if top === root {
            present(from: root, showing: .theme(theme))
        } else {
            top.showAlert(
                title: "Theme Imported",
                message: "'\(theme.title)' is in Settings > Appearance > Custom Themes.")
        }
    }

    // MARK: Being dismissed

    /// Whether a swipe may simply take the sheet away.
    ///
    /// Only when there is nothing to say. Returning false here is what turns
    /// the gesture into `presentationControllerDidAttemptToDismiss`, which is
    /// where the same alert the Done button raises gets its chance.
    func presentationControllerShouldDismiss(_ controller: UIPresentationController) -> Bool {
        consequences() == nil
    }

    func presentationControllerDidAttemptToDismiss(_ controller: UIPresentationController) {
        done()
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Settings"
        navigationItem.largeTitleDisplayMode = .automatic
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak self] _ in self?.done() })

        // On the bar rather than on a custom title view, as the large title isn't a view we get to
        // supply. The bar is shared with every screen pushed over this one, hence the check in
        // `revealDebugTools`.
        let reveal = UITapGestureRecognizer(target: self, action: #selector(revealDebugTools))
        reveal.numberOfTapsRequired = 3
        reveal.cancelsTouchesInView = false
        reveal.delegate = self
        navigationController?.navigationBar.addGestureRecognizer(reveal)
    }

    /// Closes the sheet as Done does, when it's open with nothing over it, for
    /// Esc; see `TctiApplication`. Whether it did.
    static func closeForEscape() -> Bool {
        guard
            let navigation = ViewController.active?.presentedViewController
                as? SettingsNavigationController,
            navigation.presentedViewController == nil,
            let root = navigation.viewControllers.first as? SettingsViewController
        else { return false }

        root.done()
        return true
    }

    /// Posted on the main queue when the settings sheet has gone, however it
    /// was closed; see `SettingsNavigationController`.
    static let didClose = Notification.Name("io.ara.tctish.settings.didClose")

    /// Posted on the main queue as the settings sheet comes up.
    static let willOpen = Notification.Name("io.ara.tctish.settings.willOpen")

    /// Whether the settings sheet is up.
    static var isOpen: Bool {
        ViewController.active?.presentedViewController is SettingsNavigationController
    }

    @objc private func revealDebugTools() {
        guard navigationController?.topViewController === self, !Self.debugToolsRevealed else {
            return
        }

        Log.ui.note("settings: debug tools revealed")
        Self.debugToolsRevealed = true
        reload()
    }

    /// Keeps the taps off the bar's buttons, so Done is never held up waiting
    /// to see whether a second and third tap are coming.
    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool
    {
        var view = touch.view
        while let current = view {
            if current is UIControl { return false }
            view = current.superview
        }
        return true
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var sections = [
            SettingsSection(
                header: nil,
                footer: nil,
                rows: [
                    SettingsRow(
                        id: "virtual-machine",
                        title: "Virtual Machine",
                        symbol: "server.rack",
                        accessory: .disclosure,
                        select: { [weak self] in
                            self?.push(VirtualMachineSettingsViewController())
                        }),
                    SettingsRow(
                        id: "storage",
                        title: "Storage",
                        symbol: "internaldrive",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(StorageSettingsViewController()) }),
                    SettingsRow(
                        id: "network",
                        title: "Network",
                        symbol: "network",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(NetworkSettingsViewController()) }),
                    SettingsRow(
                        id: "terminals",
                        title: "Terminals",
                        symbol: "terminal",
                        accessory: .disclosure,
                        select: { [weak self] in
                            self?.push(TerminalsSettingsViewController())
                        }),
                    SettingsRow(
                        id: "keyboard",
                        title: "Keyboard",
                        symbol: "keyboard",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(KeyboardSettingsViewController()) }),
                    SettingsRow(
                        id: "appearance",
                        title: "Appearance",
                        symbol: "paintbrush",
                        accessory: .disclosure,
                        select: { [weak self] in
                            self?.push(AppearanceSettingsViewController())
                        }),
                    SettingsRow(
                        id: "security",
                        title: "Security",
                        symbol: "lock.shield",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(SecuritySettingsViewController()) }),
                ]),

            SettingsSection(
                header: "In the Foreground",
                footer:
                    "Keep Screen Awake stops the screen locking while tctiSH is open. The screen uses more battery while it stays on.",
                rows: [
                    SettingsRow(
                        id: "keep-screen-awake",
                        title: "Keep Screen Awake",
                        symbol: "sun.max",
                        toggle: ToggleValue(
                            isOn: AppSetting.keepScreenAwake.bool,
                            commit: {
                                AppSetting.keepScreenAwake.set($0)
                                ScreenAwake.apply()
                            }))
                ]),

            SettingsSection(
                header: nil,
                footer:
                    "Permissions are under the control of the operating system.",
                rows: [
                    SettingsRow(
                        id: "ios-settings",
                        title: "tctiSH in iOS Settings",
                        symbol: "gearshape",
                        accessory: .disclosure,
                        select: { Self.openSystemSettings() })
                ]),

            SettingsSection(
                header: nil,
                footer:
                    "System Info describes tctiSH and this device. Copy it for bug reports using the share button.",
                rows: [
                    SettingsRow(
                        id: "system-info",
                        title: "System Info",
                        symbol: "info.circle",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(SystemInfoViewController()) })
                ]),
        ]

        if Self.debugToolsRevealed {
            sections.append(
                SettingsSection(
                    header: nil,
                    footer: nil,
                    rows: [
                        SettingsRow(
                            id: "debug-tools",
                            title: "Debug Tools",
                            symbol: "ladybug",
                            accessory: .disclosure,
                            select: { [weak self] in self?.push(DebugToolsViewController()) })
                    ]))
        }

        return sections
    }

    // MARK: The fixed choices

    fileprivate static let resumeOptions = [
        SettingsOption(title: "Restore Linux State", value: "persistent_boot"),
        SettingsOption(title: "Recovery Boot", value: "recovery_boot"),
        SettingsOption(title: "Boot From Snapshot", value: "snapshot_boot"),
        SettingsOption(title: "Clean Reboot", value: "clean_boot"),
    ]

    fileprivate static let jitOptions = ExecutionMode.allCases.map {
        SettingsOption(title: $0.title, value: $0.rawValue)
    }

    /// Which backend the VM is on, as a switch that moves it to the other.
    /// Grayed out before QEMU is up and while a switch is under way.
    fileprivate static func backendRows(on screen: SettingsListViewController) -> [SettingsRow] {
        let running = Backend.current
        let busy = Backend.isBusy

        return [
            SettingsRow(
                id: "backend",
                title: busy ? "Switching…" : "Running with JIT",
                symbol: running == .native ? "hare" : "tortoise",
                toggle: ToggleValue(
                    isOn: running == .native,
                    isEnabled: running != nil && !busy,
                    commit: { [weak screen] on in
                        screen?.confirmSwitch(to: on ? .native : .tcti)
                    }))
        ]
    }

    /// The label for whatever `setting` currently holds.
    ///
    /// Falls back to the stored value itself, so a setting left holding
    /// something this build no longer offers shows what it is rather than
    /// showing nothing.
    fileprivate static func label(_ options: [SettingsOption<String>], for setting: AppSetting)
        -> String
    {
        let value = setting.string
        return options.first { $0.value == value }?.title ?? value
    }

    /// The foreground's count, and what Linux has instead, while that differs.
    fileprivate static var vcpuDetail: String {
        let wanted = Vcpus.foreground
        guard let present = Vcpus.present, present != wanted, Vcpus.wanted == wanted else {
            return "\(wanted)"
        }
        return Vcpus.isChanging ? "\(wanted) (changing)" : "\(wanted) (Linux has \(present))"
    }

    /// A file cache budget, as Settings shows it.
    fileprivate static func fileCacheTitle(_ budget: Int) -> String {
        switch budget {
        case 0: "Keep All"
        case 1024...: "\(budget / 1024) GB"
        default: "\(budget) MB"
        }
    }

    /// A background share, and the count it comes to now.
    fileprivate static func shareTitle(_ share: BackgroundShare) -> String {
        let count = share.count(of: Vcpus.foreground)
        return "\(share.title) (\(count))"
    }

    /// Opens this app's page in the Settings app.
    private static func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: Leaving

    /// Says what the changes will cost, on the way out.
    ///
    /// On dismissal rather than on each row: someone stepping through a ladder
    /// to see what is on offer should not be warned once per tap, and what
    /// matters is the change they settled on.
    fileprivate func done() {
        guard let message = consequences() else {
            dismiss(animated: true)
            return
        }

        let alert = UIAlertController(
            title: "Restart Needed", message: message, preferredStyle: .alert)
        alert.addAction(
            UIAlertAction(title: "OK", style: .default) { [weak self] _ in
                self?.dismiss(animated: true)
            })

        // From the navigation controller, because a swipe can be answered while a sub-screen is
        // pushed and this one is covered by it.
        (navigationController ?? self).present(alert, animated: true)
    }

    /// What to say about what changed.
    private func consequences() -> String? {
        // Nothing has booted yet, so everything changed here applies to the boot about to happen.
        guard !AppDelegate.bootHeldForSettings else { return nil }

        if VmMemory.selected != onEntry.memory {
            return
                "Linux will start again from scratch the next time you open tctiSH. Anything in the resumed session is lost."
        }

        if AppSetting.diskName.string != onEntry.diskName {
            return
                "tctiSH will use a different disk image the next time you open it. The session you have now is untouched, and "
                + "stays on the disk it is already using."
        }

        var waiting: [String] = []
        if CodeCache.bootSignature != onEntry.codeCache { waiting.append("code cache size") }
        if AppSetting.resumeBehavior.string != onEntry.resumeBehavior {
            waiting.append("close behavior")
        }
        if AppSetting.bootSnapshot.string != onEntry.bootSnapshot {
            waiting.append("boot snapshot")
        }

        guard !waiting.isEmpty else { return nil }

        return "The new \(Self.list(waiting)) takes effect the next time you open tctiSH. Your "
            + "resumed session is not affected."
    }

    /// Joins names the way a sentence would.
    private static func list(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + (items.last ?? "")
    }
}

// MARK: - Virtual Machine

/// The virtual machine: its size, how it starts and stops, JIT, and what it
/// does in the background. Where it's stored is Storage's.
private final class VirtualMachineSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Virtual Machine"
        navigationItem.largeTitleDisplayMode = .never

        followBackend()
        followVcpus()
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        [
            SettingsSection(
                header: "Virtual Machine",
                footer:
                    "VM Memory sets how much RAM is given to Linux. vCPUs sets how many processors it has, updated live. Code Cache determines how much memory is used to hold translated x86_64 code.",
                rows: [
                    SettingsRow(
                        id: "memory",
                        title: "VM Memory",
                        detail: Mebibytes.describe(VmMemory.selected),
                        symbol: "memorychip",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(VmMemoryViewController()) }),
                    SettingsRow(
                        id: "vcpus",
                        title: "vCPUs",
                        detail: SettingsViewController.vcpuDetail,
                        symbol: "cpu.fill",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(VcpuCountViewController()) }),
                    SettingsRow(
                        id: "code-cache",
                        title: "Code Cache",
                        detail: CodeCache.summary,
                        symbol: "cpu",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(CodeCacheViewController()) }),
                ]),

            SettingsSection(
                header: "Startup",
                footer: "What your terminal environment does when you close the app.",
                rows: [
                    SettingsRow(
                        id: "resume",
                        title: "On App Close",
                        detail: SettingsViewController.label(
                            SettingsViewController.resumeOptions, for: .resumeBehavior),
                        symbol: "arrow.clockwise",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushResumeBehavior() })
                ]),

            SettingsSection(
                header: "JIT",
                footer:
                    "Execution Mode decides when tctiSH runs Linux with JIT, which is much faster, and when with TCTI, which always works. Flush JIT Buffers gives memory back while running with TCTI, requiring the loopback when returning to JIT but saving memory.",
                rows: [
                    SettingsRow(
                        id: "jit",
                        title: "Execution Mode",
                        detail: SettingsViewController.label(
                            SettingsViewController.jitOptions, for: .jitMode),
                        symbol: "bolt",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushJitMode() })
                ] + SettingsViewController.backendRows(on: self) + [
                    SettingsRow(
                        id: "flush-jit-buffers",
                        title: "Flush JIT Buffers",
                        symbol: "arrow.3.trianglepath",
                        toggle: ToggleValue(
                            isOn: AppSetting.flushJitBuffers.bool,
                            commit: {
                                AppSetting.flushJitBuffers.set($0)
                                Backend.flushSettingChanged()
                            }))
                ]),

            SettingsSection(
                header: "In the Background",
                footer:
                    "Keep Running ensures that Linux keeps running after you leave tctiSH. Run Indefinitely avoids the need to confirm you want the activity to continue after some time, but makes it impossible to cancel the task from the activity after a certain point. vCPUs and vCPU cores apply here once your session is saved, only in the background.",
                rows: [
                    SettingsRow(
                        id: "keep-running",
                        title: "Keep Running",
                        symbol: "play.circle",
                        toggle: ToggleValue(
                            isOn: AppSetting.keepRunningInBackground.bool,
                            commit: { [weak self] in
                                AppSetting.keepRunningInBackground.set($0)
                                self?.reload()
                            })),
                    SettingsRow(
                        id: "keep-running-indefinitely",
                        title: "Run Indefinitely",
                        symbol: "infinity",
                        toggle: ToggleValue(
                            isOn: AppSetting.keepRunningIndefinitely.bool,
                            isEnabled: AppSetting.keepRunningInBackground.bool,
                            commit: { AppSetting.keepRunningIndefinitely.set($0) })),
                    SettingsRow(
                        id: "background-vcpus",
                        title: "vCPUs",
                        detail: SettingsViewController.shareTitle(Vcpus.backgroundShare),
                        symbol: "cpu.fill",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushBackgroundShare() }),
                    SettingsRow(
                        id: "background-vcpu-cores",
                        title: "vCPU Cores",
                        detail: Vcpus.backgroundCores.title,
                        symbol: "square.grid.2x2",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushBackgroundVcpuCores() }),
                ]),

            SettingsSection(
                header: "On Suspend",
                footer:
                    "File Cache sets how much recently read file data Linux keeps when your session is saved. Release Memory gives Linux's memory back to iOS once your session is saved. Release Code Cache additionally gives back all of the translated code that has to be regenerated on resume. With Keep Running on, Release Memory and Release Code Cache wait until it stops.",
                rows: [
                    SettingsRow(
                        id: "file-cache-budget",
                        title: "File Cache",
                        detail: SettingsViewController.fileCacheTitle(
                            AppSetting.fileCacheBudget.integer),
                        symbol: "doc.on.doc",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushFileCacheBudget() }),
                    SettingsRow(
                        id: "park",
                        title: "Release Memory",
                        symbol: "memorychip.fill",
                        toggle: ToggleValue(
                            isOn: AppSetting.parkInBackground.bool,
                            commit: { [weak self] in
                                AppSetting.parkInBackground.set($0)
                                self?.reload()
                            })),
                    SettingsRow(
                        id: "release-code-cache",
                        title: "Release Code Cache",
                        symbol: "cpu",
                        toggle: ToggleValue(
                            isOn: AppSetting.releaseCodeCacheInBackground.bool,
                            isEnabled: AppSetting.parkInBackground.bool,
                            commit: { AppSetting.releaseCodeCacheInBackground.set($0) })),
                ]),
        ]
    }

    private func pushResumeBehavior() {
        push(
            OptionListViewController(
                title: "On Close",
                footer: "Restore Linux State picks the session up where you left it. Recovery "
                    + "Boot and Clean Reboot both start Linux again from nothing. Boot From Snapshot loads the snapshot named under "
                    + "Storage.",
                options: SettingsViewController.resumeOptions,
                selected: { AppSetting.resumeBehavior.string },
                choose: { AppSetting.resumeBehavior.set($0) }))
    }

    private func pushJitMode() {
        push(
            OptionListViewController(
                title: "Execution Mode",
                footer:
                    "JIT is much faster, but needs external support. TCTI is slower, but always works.\n\nAlways JIT waits for JIT when tctiSH opens, and switches to it by itself if it arrives later. The Dynamic modes start with JIT when it can be had at once, and otherwise with TCTI straight away, offering JIT once it can be had (Ask) or switching to it by themselves (Auto); they also offer TCTI, or switch to it, when the code cache needs to grow and JIT's can't. Never JIT always runs with TCTI. A change applies straight away.",
                options: SettingsViewController.jitOptions,
                selected: { AppSetting.jitMode.string },
                choose: {
                    AppSetting.jitMode.set($0)
                    Backend.modeChanged()
                }))
    }

    private func pushBackgroundShare() {
        push(
            OptionListViewController(
                title: "Background vCPUs",
                footer: "How many of the foreground's \(Vcpus.foreground) vCPUs Linux keeps "
                    + "while tctiSH is in the background.",
                options: BackgroundShare.allCases.map {
                    SettingsOption(title: SettingsViewController.shareTitle($0), value: $0)
                },
                selected: { Vcpus.backgroundShare },
                choose: { Vcpus.backgroundShare = $0 }))
    }

    private func pushFileCacheBudget() {
        push(
            OptionListViewController(
                title: "File Cache",
                footer: "How much recently read file data Linux keeps in memory when your "
                    + "session is saved. The most used is kept; the rest is read from the disk "
                    + "again when it's next needed. Keep All keeps everything.",
                options: GuestPreparation.fileCacheBudgets.map {
                    SettingsOption(title: SettingsViewController.fileCacheTitle($0), value: $0)
                },
                selected: { AppSetting.fileCacheBudget.integer },
                choose: { AppSetting.fileCacheBudget.set($0) }))
    }

    private func pushBackgroundVcpuCores() {
        let footer =
            "Where Linux's vCPUs run while tctiSH is in the background. Linux runs significantly slower on the efficiency cores."
            + "Any Core leaves the choice to iOS. In the foreground, Linux always runs "
            + "on any core."
            + (Vcpus.coreClusters.map {
                " This device has \($0.performance) performance and \($0.efficiency) "
                    + "efficiency cores."
            } ?? "")

        push(
            OptionListViewController(
                title: "Background vCPU Cores",
                footer: footer,
                options: CoreClass.allCases.map { SettingsOption(title: $0.title, value: $0) },
                selected: { Vcpus.backgroundCores },
                choose: { Vcpus.backgroundCores = $0 }))
    }
}

// MARK: - Network

/// Network settings for the app and the VM.
private final class NetworkSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Network"
        navigationItem.largeTitleDisplayMode = .never

        observers.append(
            NotificationCenter.default.addObserver(
                forName: JitRoute.settingsDidChange, object: nil, queue: .main
            ) { [weak self] _ in self?.reload() })
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        [
            SettingsSection(
                header: nil,
                footer: "JIT configures how tctiSH reaches this device's debugging service.",
                rows: [
                    SettingsRow(
                        id: "jit",
                        title: "JIT",
                        detail: JitRoute.isDirectSetUp ? "Direct Connect" : "Loopback",
                        symbol: "bolt",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(JitNetworkSettingsViewController()) })
                ])
        ]
    }
}

// MARK: - JIT under Network

/// How JIT reaches this device's debugging service: Direct Connect, the
/// loopback, and in builds that include it, the tunnel bundled with the app.
private final class JitNetworkSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "JIT"
        navigationItem.largeTitleDisplayMode = .never

        // A shortcut can flip Direct Connect and Start for JIT while this page is showing.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: JitRoute.settingsDidChange, object: nil, queue: .main
            ) { [weak self] _ in self?.reload() })

        #if TCTISH_TUNNEL
            // AppStatus reads VPN settings again on the way back to tctiSH, and a change it finds
            // posts `didChange`, which reloads the page.
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: BundledTunnel.didChange, object: nil, queue: .main
                ) { [weak self] _ in self?.reload() })
            BundledTunnel.load()
        #endif
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var sections = [directConnectSection()]

        #if TCTISH_TUNNEL
            sections.append(tunnelSection())
        #endif

        sections.append(
            SettingsSection(
                header: "Loopback",
                footer: "Loopback controls how the app finds the tunnel it needs for JIT.",
                rows: [
                    SettingsRow(
                        id: "loopback",
                        title: "Loopback",
                        detail: LoopbackSettingsViewController.summary,
                        symbol: "arrow.uturn.backward.circle",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(LoopbackSettingsViewController()) })
                ]))

        return sections
    }

    // MARK: Direct Connect

    private func directConnectSection() -> SettingsSection {
        SettingsSection(
            header: "Direct Connect",
            footer:
                "Direct Connect reaches this device's debugging service with no loopback. Requires Wi-Fi or Personal Hotspot to be enabled, and is used ahead of any loopback when enabled and working.",
            rows: [
                SettingsRow(
                    id: "direct-connect",
                    title: "Direct Connect",
                    symbol: "point.3.connected.trianglepath.dotted",
                    toggle: ToggleValue(
                        isOn: AppSetting.directConnect.bool,
                        commit: { [weak self] isOn in self?.directConnectChanged(isOn) })),
                SettingsRow(
                    id: "direct-record",
                    title: "Classic Pairing File",
                    detail: DirectLockdown.hasPairing ? "Present" : "Missing",
                    symbol: "key",
                    select: { [weak self] in self?.importDirectRecord() }),
            ])
    }

    /// Turns Direct Connect on or off. If enabled but with no Classic pairing
    /// file it will ask for one. It remains disabled unless one is provided.
    private func directConnectChanged(_ isOn: Bool) {
        guard isOn, !DirectLockdown.hasPairing else {
            JitRoute.setDirectConnect(isOn)
            return
        }

        let alert = UIAlertController(
            title: "Classic Pairing File",
            message: "Direct Connect needs a Classic pairing file. Choose one to turn it on.",
            preferredStyle: .alert)
        alert.addAction(
            UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in self?.reload() })
        alert.addAction(
            UIAlertAction(title: "Choose File", style: .default) { [weak self] _ in
                self?.importDirectRecord(turningOn: true)
            })
        present(alert, animated: true)
    }

    /// Asks for a Classic pairing file, and turns Direct Connect on once it's
    /// in if `turningOn`.
    private func importDirectRecord(turningOn: Bool = false) {
        // The import waits on a picker presented from the main thread, so it can't run there.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = DirectLockdown.importPairing()

            DispatchQueue.main.async { [weak self] in
                switch result {
                case .imported:
                    DirectFailure.forget()
                    if turningOn {
                        JitRoute.setDirectConnect(true)
                    } else {
                        NotificationCenter.default.post(
                            name: JitRoute.settingsDidChange, object: nil)
                    }

                    // Any offer of a loopback pairing file is moot now, and the device can be
                    // prepared over the direct route.
                    if AppSetting.directConnect.bool { JitEnablement.pairingFileArrived() }
                case .cancelled:
                    break
                case .failed(let reason):
                    self?.showAlert(title: "Couldn't Import Classic Pairing File", message: reason)
                }
                self?.reload()
            }
        }
    }

    #if TCTISH_TUNNEL
        private func tunnelSection() -> SettingsSection {
            var rows: [SettingsRow] = []

            switch BundledTunnel.state {
            case .loading:
                rows.append(
                    SettingsRow(
                        id: "tunnel-status", title: "Status", detail: BundledTunnel.summary,
                        symbol: "info.circle"))

            case .absent:
                rows.append(
                    SettingsRow(
                        id: "tunnel-add",
                        title: "Add to VPN Settings",
                        symbol: "plus.circle",
                        select: { [weak self] in
                            BundledTunnel.add { self?.report($0, doing: "Add Tunnel") }
                        }))

            case .present:
                rows += [
                    SettingsRow(
                        id: "tunnel-running",
                        title: BundledTunnel.name,
                        symbol: "arrow.uturn.backward.circle",
                        toggle: ToggleValue(
                            isOn: BundledTunnel.isRunning,
                            commit: { [weak self] isOn in
                                BundledTunnel.setRunning(isOn) {
                                    self?.report(
                                        $0, doing: isOn ? "Turn On Tunnel" : "Turn Off Tunnel")
                                }
                            })),
                    SettingsRow(
                        id: "tunnel-status", title: "Status", detail: BundledTunnel.summary,
                        symbol: "info.circle"),
                    SettingsRow(
                        id: "tunnel-starts-for-jit",
                        title: "Start for JIT",
                        symbol: "bolt",
                        toggle: ToggleValue(
                            isOn: AppSetting.tunnelStartsForJit.bool,
                            commit: { BundledTunnel.setStartsForJit($0) })),
                    SettingsRow(
                        id: "tunnel-remove",
                        title: "Remove from VPN Settings",
                        symbol: "minus.circle",
                        select: { [weak self] in
                            BundledTunnel.remove { self?.report($0, doing: "Remove Tunnel") }
                        },
                        isDestructive: true),
                ]
            }

            // Said here as well as in the pill, which brings people to this page.
            if BundledTunnel.overridesPin, let pinned = TunnelProbe.pinnedInterfaceAddress {
                rows.append(
                    SettingsRow(
                        id: "tunnel-overrides-pin",
                        title: "Pinned Interface Ignored",
                        detail: pinned,
                        symbol: "exclamationmark.triangle",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(LoopbackSettingsViewController()) }))
            }

            return SettingsSection(
                header: "Bundled Tunnel",
                footer:
                    "A bundle tunnel that provides loopback for enabling JIT. Once added to the device's VPN configuration, it can be toggled here or there. Start for JIT turns it during app launch if required. While it's on, JIT will ignore Pinned Interface.",
                rows: rows)
        }

        /// Says what went wrong, if anything did, and reloads the rows so that
        /// a switch whose change failed flips back.
        private func report(_ error: Error?, doing action: String) {
            guard let error else { return }
            reload()
            Log.network.warn(
                "tunnel: couldn't \(action.lowercased()): \(error.localizedDescription)")
            showAlert(title: "Couldn't \(action)", message: error.localizedDescription)
        }
    #endif
}

// MARK: - Loopback

/// Settings for the loopback, the tunnel JIT reaches the device through: which
/// tunnel it is.
private final class LoopbackSettingsViewController: SettingsListViewController {

    /// What the Loopback row on the JIT page under Network says.
    static var summary: String {
        if let pinned = TunnelProbe.pinnedInterfaceAddress { return pinned }
        return AppSetting.loopbackPinned.bool ? "No Valid Address" : "Any Tunnel"
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Loopback"
        navigationItem.largeTitleDisplayMode = .never

        // The loopback is turned on in another app, so coming back from it should show its tunnel.
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self, viewIfLoaded?.window != nil else { return }
                reload()
            })
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let isPinned = AppSetting.loopbackPinned.bool
        let pinned = TunnelProbe.pinnedInterfaceAddress

        var interfaceRows = [
            SettingsRow(
                id: "loopback-pinned",
                title: "Pinned Interface",
                symbol: "pin",
                toggle: ToggleValue(
                    isOn: isPinned,
                    commit: { [weak self] isOn in
                        self?.change { AppSetting.loopbackPinned.set(isOn) }
                    }))
        ]
        if isPinned {
            interfaceRows.append(
                SettingsRow(
                    id: "loopback-pinned-address",
                    title: "Address",
                    symbol: "number",
                    editable: EditableValue(
                        text: AppSetting.loopbackPinnedAddress.string,
                        placeholder: "IPv4 address",
                        keyboard: .numbersAndPunctuation,
                        commit: { [weak self] text in self?.addressTyped(text) })))

            // A row of its own rather than the footer: a changed footer reloads its section, which
            // would take the keyboard away from the address mid-word.
            if pinned == nil {
                let text = AppSetting.loopbackPinnedAddress.string
                interfaceRows.append(
                    SettingsRow(
                        id: "loopback-pinned-invalid",
                        title: "Using Any Tunnel",
                        detail: text.trimmingCharacters(in: .whitespaces).isEmpty
                            ? "No address" : "Not an IPv4 address",
                        symbol: "exclamationmark.triangle"))
            }
        }

        let tunnels = TunnelProbe.candidateInterfaces()
        let tunnelRows =
            tunnels.isEmpty
            ? [SettingsRow(id: "no-tunnels", title: "None")]
            : tunnels.map { tunnel in
                SettingsRow(
                    // Both parts, as a tunnel can have more than one address.
                    id: "tunnel-\(tunnel.name)-\(tunnel.address)",
                    title: tunnel.address,
                    detail: tunnel.name,
                    accessory: .option(chosen: tunnel.address == pinned),
                    select: { [weak self] in
                        self?.change {
                            AppSetting.loopbackPinnedAddress.set(tunnel.address)
                            AppSetting.loopbackPinned.set(true)
                        }
                    })
            }

        return [
            SettingsSection(
                header: "Interface",
                footer:
                    "With Pinned Interface off, tctiSH tries to connect on any tunnel which can slightly delay launch. With it on, tctiSH looks only for the tunnel at that address.",
                rows: interfaceRows),

            SettingsSection(
                header: "Tunnels Up Now",
                footer:
                    "JIT reaches this device's debugging service at \(TunnelProbe.defaultAddress) through loopback: a tunnel that sends that address straight back to this device. Tap a tunnel to pin it.",
                rows: tunnelRows),
        ]
    }

    /// Makes a change to the pinning from a switch or a tap, and has JIT looked
    /// for again with it.
    ///
    /// Editing ends first: a field being typed into is left alone by
    /// `reload()`, so it would keep the old text and write it back at the next
    /// keystroke.
    private func change(_ apply: () -> Void) {
        view.endEditing(true)
        apply()
        reload()
        Backend.conditionsMayHaveChanged()
    }

    /// Saves the address as it is typed. JIT is looked for again only when the
    /// address in use changes, not at every keystroke.
    private func addressTyped(_ text: String) {
        let before = TunnelProbe.pinnedInterfaceAddress
        AppSetting.loopbackPinnedAddress.set(text)
        reload()

        if TunnelProbe.pinnedInterfaceAddress != before {
            Backend.conditionsMayHaveChanged()
        }
    }
}

// MARK: - Storage

/// Where the session is kept: the disk image and boot snapshot names, and
/// compacting the disk.
private final class StorageSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Storage"
        navigationItem.largeTitleDisplayMode = .never

        followCompaction()
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        [
            SettingsSection(
                header: "Storage",
                footer:
                    "Where your session is stored. A disk name that doesn't yet exist creates a fresh machine.\n\nThe disk image grows as Linux writes, and free space goes back to iOS without truncating. Compact Disk copies what Linux is using into a fresh image while Linux keeps running, and then swaps it seamlessly for you.",
                rows: [
                    SettingsRow(
                        id: "disk-name",
                        title: "Disk Name",
                        symbol: "rectangle.and.pencil.and.ellipsis",
                        editable: EditableValue(
                            text: AppSetting.diskName.string,
                            placeholder: "disk",
                            commit: { AppSetting.diskName.set($0) })),
                    SettingsRow(
                        id: "boot-snapshot",
                        title: "Boot Snapshot",
                        symbol: "externaldrive.badge.timemachine",
                        editable: EditableValue(
                            text: AppSetting.bootSnapshot.string,
                            placeholder: "none",
                            commit: { AppSetting.bootSnapshot.set($0) })),
                    Self.compactionRow(on: self),
                ]),

            SettingsSection(
                header: "Shared Folders",
                footer:
                    "Write-Back Caching holds Linux's writes to shared folders briefly and writes them out in larger pieces, which is much faster. While tctiSH is open, a file written in Linux can take up to 30 seconds to appear in the Files app; everything is written out before tctiSH goes into the background. A change applies to /ios_host at the next boot.",
                rows: [
                    SettingsRow(
                        id: "shared-folder-write-back",
                        title: "Write-Back Caching",
                        symbol: "folder.badge.gearshape",
                        toggle: ToggleValue(
                            isOn: AppSetting.sharedFolderWriteBack.bool,
                            commit: { AppSetting.sharedFolderWriteBack.set($0) }))
                ]),
        ]
    }
}

// MARK: - Terminals

/// The TTYs: their defaults, and which of the system TTYs the switcher shows.
private final class TerminalsSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    /// The scrollback lengths offered, in standard 80-column lines.
    private static let scrollbacks = [500, 1000, 2000, 5000, 10000]

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Terminals"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let named = AppSetting.ttyDefaultNames.stringsByKey.count
        let anyShown = AppSetting.showKernelLog.bool || AppSetting.showVmManagement.bool

        return [
            SettingsSection(
                header: "Defaults",
                footer:
                    "For every terminal. A terminal's menu in the switcher allows changing these for it alone.",
                rows: [
                    SettingsRow(
                        id: "scrollback",
                        title: "Scrollback",
                        detail: "\(AppSetting.scrollback.integer.formatted()) lines",
                        symbol: "scroll",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushScrollback() }),
                    SettingsRow(
                        id: "default-names",
                        title: "Names",
                        detail: named == 0 ? "None" : "\(named)",
                        symbol: "character.cursor.ibeam",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(TTYNamesViewController()) }),
                ]),

            SettingsSection(
                header: "Startup",
                footer:
                    "Start a program in place of sh when a terminal's session starts. Falls back to sh in case of failure. The Kernel Log's recovery login always uses sh.",
                rows: [
                    SettingsRow(
                        id: "default-command",
                        title: "Command",
                        symbol: "apple.terminal",
                        editable: EditableValue(
                            text: AppSetting.defaultCommand.string,
                            placeholder: "sh",
                            commit: {
                                AppSetting.defaultCommand.set($0)
                                DefaultCommand.shared.settingChanged()
                            }))
                ]),

            SettingsSection(
                header: "System Terminals",
                footer:
                    "Kernel Log streams the kernel log and also provides a recovery login when needed. VM Management is QEMU's monitor. Both run regardless of visibility. Closing the last terminal while both are hidden opens a new one.\n\nSwiping across the Show Terminals button, or pressing ⌘⇧[ and ⌘⇧], moves through open terminals. The system terminals shown can be included.",
                rows: [
                    SettingsRow(
                        id: "show-kernel-log",
                        title: "Show Kernel Log",
                        symbol: "text.alignleft",
                        toggle: ToggleValue(
                            isOn: AppSetting.showKernelLog.bool,
                            commit: { [weak self] in
                                TTYs.shared.setShown(
                                    .kernelLog, $0,
                                    in: (self?.presentingViewController as? ViewController)?
                                        .ttyWindow)
                                self?.reload()
                            })),
                    SettingsRow(
                        id: "show-vm-management",
                        title: "Show VM Management",
                        symbol: "slider.horizontal.3",
                        toggle: ToggleValue(
                            isOn: AppSetting.showVmManagement.bool,
                            commit: { [weak self] in
                                TTYs.shared.setShown(
                                    .vmManagement, $0,
                                    in: (self?.presentingViewController as? ViewController)?
                                        .ttyWindow)
                                self?.reload()
                            })),
                    SettingsRow(
                        id: "step-through-system-ttys",
                        title: "Include When Switching",
                        symbol: "arrow.left.arrow.right",
                        toggle: ToggleValue(
                            isOn: AppSetting.stepThroughSystemTTYs.bool,
                            isEnabled: anyShown,
                            commit: { AppSetting.stepThroughSystemTTYs.set($0) })),
                ]),
        ] + windowSections
    }

    /// On iPad, which has windows: what closing one does to the programs in its
    /// terminals.
    private var windowSections: [SettingsSection] {
        guard WindowScenes.areAvailable else { return [] }
        return [
            SettingsSection(
                header: "Windows",
                footer:
                    "Closing a window closes its terminals. Programs running in them can keep running for the next terminals that open on their consoles, or end.\n\nA window closed from Show All Windows while tctiSH isn't in front, or one that iPadOS doesn't bring back when tctiSH is opened again, always keeps its programs running.\n\nClosing a window's last terminal closes the window unless it's the only window.",
                rows: [
                    SettingsRow(
                        id: "keep-programs-when-closing-window",
                        title: "Keep Programs Running When Closing a Window",
                        symbol: "macwindow",
                        toggle: ToggleValue(
                            isOn: AppSetting.keepProgramsWhenClosingWindow.bool,
                            commit: {
                                AppSetting.keepProgramsWhenClosingWindow.set($0)
                                // The menu names the item under Close Window for this.
                                UIMenuSystem.main.setNeedsRebuild()
                            }))
                ])
        ]
    }

    private func pushScrollback() {
        push(
            OptionListViewController(
                title: "Scrollback",
                footer:
                    "How much each terminal keeps once it has scrolled off the screen. Every 80 columns is counted as a line if the line is longer than that.",
                options: Self.scrollbacks.map {
                    SettingsOption(title: "\($0.formatted()) lines", value: $0)
                },
                selected: { AppSetting.scrollback.integer },
                choose: { AppSetting.scrollback.set($0) }))
    }
}

/// The names that TTYs on each console go by until they are renamed.
private final class TTYNamesViewController: SettingsListViewController {

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Names"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let names = AppSetting.ttyDefaultNames.stringsByKey

        return [
            SettingsSection(
                header: nil,
                footer:
                    "What a terminal is called until it is renamed. Left empty, a terminal is called by its console's name.",
                rows: (0..<TTY.userLimit).map { number in
                    let device = "hvc\(number)"
                    return SettingsRow(
                        id: device,
                        title: device,
                        editable: EditableValue(
                            text: names[device] ?? "",
                            placeholder: device,
                            capitalization: .words,
                            commit: { TTYs.shared.setDefaultName($0, ofConsole: device) }))
                })
        ]
    }
}

// MARK: - Keyboard

/// The key bar above the software keyboard, and who gets ⌘ on a hardware one.
private final class KeyboardSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Keyboard"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let pinned = BarKey.pinned

        return [
            SettingsSection(
                header: "Key Bar",
                footer:
                    "Terminal keys unavailable on a software keyboard. Pinned keys sit on the bar, and More has the rest.",
                rows: [
                    SettingsRow(
                        id: "pinned-keys",
                        title: "Pinned Keys",
                        detail: pinned.isEmpty ? "None" : "\(pinned.count)",
                        symbol: "pin",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(PinnedKeysViewController()) }),
                    SettingsRow(
                        id: "hide-key-bar",
                        title: "Hide With Hardware Keyboard",
                        symbol: "keyboard",
                        toggle: ToggleValue(
                            isOn: AppSetting.hideKeyBarWithHardwareKeyboard.bool,
                            commit: { AppSetting.hideKeyBarWithHardwareKeyboard.set($0) })),
                    SettingsRow(
                        id: "arrow-repeat-delay",
                        title: "Arrow Repeat Delay",
                        symbol: "timer",
                        slider: SliderValue(
                            value: Float(ArrowRepeat.delay),
                            range: Float(ArrowRepeat.shortest)...Float(ArrowRepeat.longest),
                            step: Float(ArrowRepeat.step),
                            label: { ArrowRepeat.label(TimeInterval($0)) },
                            commit: { ArrowRepeat.delay = TimeInterval($0) })),
                ]),

            SettingsSection(
                header: "Hardware Keyboard",
                footer:
                    "Send ⌘ Shortcuts to Linux gives ⌘ to programs as Super, the Meta or Windows key, in place of tctiSH's shortcuts. tctiSH keeps only ⌘T, ⌘W,\(WindowScenes.areAvailable ? " ⌘N, ⌘⇧W," : "") ⌘, and the shortcuts that move between terminals. Programs see Super only if they use the Kitty keyboard protocol; otherwise, ⌘ with a key sends nothing.",
                rows: [
                    SettingsRow(
                        id: "send-shortcuts-to-linux",
                        title: "Send ⌘ Shortcuts to Linux",
                        symbol: "command",
                        toggle: ToggleValue(
                            isOn: AppSetting.sendShortcutsToLinux.bool,
                            commit: {
                                AppSetting.sendShortcutsToLinux.set($0)
                                UIMenuSystem.main.setNeedsRebuild()
                            }))
                ]),
        ]
    }
}

// MARK: - Appearance

/// How the terminal looks: the accent, the font, and the themes.
private final class AppearanceSettingsViewController: SettingsListViewController,
    UIDocumentPickerDelegate
{

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Appearance"
        navigationItem.largeTitleDisplayMode = .never

        reloadOnThemeChanges()
        reloadOnFontChanges()
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var accent = [
            SettingsRow(
                id: "accent-color",
                title: "Accent Color",
                symbol: "paintpalette",
                color: ColorValue(
                    color: Accent.color,
                    commit: { [weak self] color in
                        let wasCustom = Accent.custom != nil
                        Accent.set(color)
                        // Only the first change offers going back; reloading on every one would
                        // rebuild the list under the picker as it's dragged.
                        if !wasCustom { self?.reload() }
                    }))
        ]
        if Accent.custom != nil {
            accent.append(
                SettingsRow(
                    id: "default-accent-color",
                    title: "Use Default Accent Color",
                    symbol: "arrow.uturn.backward",
                    select: { [weak self] in
                        Accent.set(nil)
                        self?.reload()
                    }))
        }

        let themes = TerminalThemes.Appearance.allCases.map { appearance in
            SettingsRow(
                id: "theme-\(appearance)",
                title: appearance.themeTitle,
                detail: TerminalThemes.selected(for: appearance).title,
                symbol: appearance.symbol,
                accessory: .disclosure,
                select: { [weak self] in
                    self?.push(ThemePickerViewController(purpose: .use(appearance)))
                })
        }

        let custom = TerminalThemes.custom.map { theme in
            SettingsRow(
                id: "custom-theme-\(theme.id)",
                title: theme.title,
                image: theme.swatch,
                accessory: .disclosure,
                select: { [weak self] in self?.push(ThemeEditorViewController(theme: theme)) },
                share: { [weak self] cell in self?.share(theme, view: cell) },
                delete: { [weak self] in
                    // At once, unless terminals use it, which asks first.
                    guard TerminalThemes.appearances(using: theme.id).isEmpty else {
                        self?.confirmDeletion(of: theme) {}
                        return
                    }
                    TerminalThemes.delete(theme.id)
                })
        }

        return [
            SettingsSection(
                header: "Interface",
                footer:
                    "Accent Color tints tctiSH's buttons, icons and highlights. The picker's works in Display P3 for wide gamut support.",
                rows: accent),

            SettingsSection(
                header: "Terminal",
                footer: "The terminal theme choice (dark or light) matches the OS.",
                rows: [
                    SettingsRow(
                        id: "font",
                        title: "Font",
                        detail:
                            "\(TerminalFont.missingName ?? TerminalFont.familyName), \(AppSetting.fontSize.integer)",
                        symbol: "textformat",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(FontSettingsViewController()) })
                ] + themes),

            SettingsSection(
                header: "Custom Themes",
                footer:
                    "New Custom Theme copies the theme in use and switches to the copy. Share a theme as a .tctheme file from its editor or by swiping it right. Swipe left to delete.",
                rows: custom + [
                    SettingsRow(
                        id: "new-theme",
                        title: "New Custom Theme",
                        symbol: "plus",
                        select: { [weak self] in self?.newTheme() }),
                    SettingsRow(
                        id: "new-theme-from",
                        title: "New Custom Theme From",
                        symbol: "plus.square.on.square",
                        accessory: .disclosure,
                        select: { [weak self] in
                            self?.push(ThemePickerViewController(purpose: .base))
                        }),
                    SettingsRow(
                        id: "import-theme",
                        title: "Import Theme…",
                        symbol: "square.and.arrow.down",
                        select: { [weak self] in self?.importTheme() }),
                ]),
        ]
    }

    // MARK: Custom themes

    /// Copies the theme in use for the appearance iOS is in, switches to the
    /// copy, and opens it, so that every change shows in the terminal at once.
    private func newTheme() {
        let appearance = TerminalThemes.Appearance(of: view)
        let theme = TerminalThemes.copy(TerminalThemes.selected(for: appearance))
        TerminalThemes.select(theme.id, for: appearance)
        push(ThemeEditorViewController(theme: theme))
    }

    private func importTheme() {
        // JSON and plain text too, for a theme written by hand or renamed on its way here
        // (theme.tctheme.txt). Anything that isn't a theme is refused with the reason.
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.terminalTheme, .json, .plainText], asCopy: true)
        picker.delegate = self
        present(picker, animated: true)
    }

    /// Adds the theme chosen, and opens it.
    func documentPicker(
        _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
    ) {
        guard let file = urls.first else { return }
        // A copy, made for the picker, to go once it's read.
        defer { try? FileManager.default.removeItem(at: file) }

        if let theme = importTheme(from: file) {
            push(ThemeEditorViewController(theme: theme))
        }
    }
}

/// The terminal font, its ligatures and the default size, with a preview above
/// the list.
private final class FontSettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    private static let fontSizes = [8, 10, 12, 14, 16, 18, 20, 22, 24, 28, 30]

    private let preview = FontPreview()

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Font"
        navigationItem.largeTitleDisplayMode = .never

        reloadOnFontChanges()
    }

    fileprivate override func makePinnedHeader() -> UIView? {
        insetPinnedHeader(preview)
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var font = [
            SettingsRow(
                id: "font",
                title: "Font",
                detail: TerminalFont.missingName ?? TerminalFont.familyName,
                symbol: "textformat",
                accessory: .disclosure,
                select: { [weak self] in self?.push(FontListViewController()) })
        ]
        if TerminalFont.chosenName != nil {
            font.append(
                SettingsRow(
                    id: "default-font",
                    title: "Use Default Font",
                    symbol: "arrow.uturn.backward",
                    select: { TerminalFont.choose(nil) }))
        }

        var footer =
            "Only monospaced fonts are listed. Any font will have nerd front icons provided, even if it does not provide its own. The default font is \(TerminalFont.defaultFamilyName)."
        if let missing = TerminalFont.missingName {
            footer +=
                " \(missing) isn't installed, so terminals use \(TerminalFont.defaultFamilyName)."
        }

        var ligatures =
            "Ligatures join character sequences into single symbols, where available."
        if !TerminalFont.hasLigatures {
            ligatures += " The font in use has none."
        }

        return [
            SettingsSection(header: nil, footer: footer, rows: font),
            SettingsSection(
                header: nil,
                footer: ligatures,
                rows: [
                    SettingsRow(
                        id: "ligatures",
                        title: "Ligatures",
                        symbol: "textformat.abc",
                        toggle: ToggleValue(
                            isOn: AppSetting.terminalLigatures.bool,
                            isEnabled: TerminalFont.hasLigatures,
                            commit: { AppSetting.terminalLigatures.set($0) }))
                ]),
            SettingsSection(
                header: nil,
                footer:
                    "Font Size is the default for every terminal. It can be changed per-terminal in the switcher menu.",
                rows: [
                    SettingsRow(
                        id: "font-size",
                        title: "Font Size",
                        detail: "\(AppSetting.fontSize.integer)",
                        symbol: "textformat.size",
                        accessory: .disclosure,
                        select: { [weak self] in self?.pushFontSize() })
                ]),
        ]
    }

    private func pushFontSize() {
        let sizes = OptionListViewController(
            title: "Font Size",
            footer: "Applies straight away.",
            options: Self.fontSizes.map { SettingsOption(title: "\($0)", value: $0) },
            selected: { AppSetting.fontSize.integer },
            choose: { AppSetting.fontSize.set($0) })
        sizes.reloadOnFontChanges()
        push(sizes)
    }
}

/// The monospaced fonts on the device, each named in its typeface.
private final class FontListViewController: SettingsListViewController {

    /// Found once, when the list opens.
    private let fonts = TerminalFont.monospaced

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Font"
        navigationItem.largeTitleDisplayMode = .never

        reloadOnFontChanges()
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        // The font in use, so the default is checked while the chosen font is missing.
        let current = TerminalFont.familyName
        let menlo = TerminalFont.defaultFamilyName

        return [
            SettingsSection(
                header: nil,
                footer: nil,
                rows: fonts.map { font in
                    SettingsRow(
                        id: "font-\(font.familyName)",
                        title: font.familyName,
                        detail: font.familyName == menlo ? "Default" : nil,
                        titleFont: font,
                        accessory: .option(chosen: font.familyName == current),
                        select: { [weak self] in
                            TerminalFont.choose(font)
                            self?.popToPage()
                        })
                })
        ]
    }
}

/// Picks a theme: the one the terminals use for an appearance, or the one a new
/// custom theme starts as a copy of.
private final class ThemePickerViewController: SettingsListViewController {

    enum Purpose {
        /// The theme the terminals use in this appearance.
        case use(TerminalThemes.Appearance)

        /// The theme a new custom theme copies.
        case base
    }

    private let purpose: Purpose

    init(purpose: Purpose) {
        self.purpose = purpose
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these screens are built in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        switch purpose {
        case .use(let appearance): title = appearance.themeTitle
        case .base: title = "New Custom Theme From"
        }
        navigationItem.largeTitleDisplayMode = .never

        reloadOnThemeChanges()
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let footer =
            switch purpose {
            case .use(let appearance):
                "Every terminal uses this theme while iOS is in \(appearance.title.lowercased())."
            case .base:
                "The new theme starts as a copy of the one chosen."
            }

        let custom = TerminalThemes.custom
        var sections = [
            SettingsSection(
                header: "Built In",
                footer: custom.isEmpty ? footer : nil,
                rows: TerminalThemes.builtIn.map(row))
        ]
        if !custom.isEmpty {
            sections.append(
                SettingsSection(header: "Custom", footer: footer, rows: custom.map(row)))
        }
        return sections
    }

    private func row(for theme: TerminalTheme) -> SettingsRow {
        let accessory: RowAccessory =
            switch purpose {
            case .use(let appearance):
                .option(chosen: TerminalThemes.selected(for: appearance).id == theme.id)
            case .base:
                .disclosure
            }

        return SettingsRow(
            id: "theme-\(theme.id)",
            title: theme.title,
            image: theme.swatch,
            accessory: accessory,
            select: { [weak self] in self?.choose(theme) })
    }

    private func choose(_ theme: TerminalTheme) {
        switch purpose {
        case .use(let appearance):
            TerminalThemes.select(theme.id, for: appearance)
            popToPage()

        case .base:
            // The editor in this screen's place, so that Back from it goes to Appearance.
            guard let navigation = navigationController, navigation.topViewController === self
            else { return }
            let editor = ThemeEditorViewController(theme: TerminalThemes.copy(theme))
            navigation.setViewControllers(
                navigation.viewControllers.dropLast() + [editor], animated: true)
        }
    }
}

/// Edits one of the user's themes, with a preview above the list that changes
/// with it. Every change is saved as it's made.
///
/// Follows changes made elsewhere, as in another window on an iPad: it shows
/// another editor's edits, and closes if the theme is deleted.
private final class ThemeEditorViewController: SettingsListViewController {

    private var theme: TerminalTheme
    private let preview: ThemePreview

    /// The appearances the Use switches were last shown for.
    private var shownUses: [TerminalThemes.Appearance] = []

    init(theme: TerminalTheme) {
        self.theme = theme
        preview = ThemePreview(theme: theme)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these screens are built in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = theme.title
        navigationItem.largeTitleDisplayMode = .never

        let share = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"), style: .plain, target: self,
            action: #selector(shareTheme(_:)))
        share.accessibilityLabel = "Share Theme"
        navigationItem.rightBarButtonItem = share

        observers.append(
            NotificationCenter.default.addObserver(
                forName: TerminalThemes.didChange, object: nil, queue: .main
            ) { [weak self] _ in self?.themesChanged() })

        // A part of the preview tapped shows the row for its color.
        preview.onTap = { [weak self] role in self?.reveal("color-\(role.key)") }

        // Short of height, as an iPhone on its side is, the preview shrinks to leave room for the
        // list.
        preview.isCompact = traitCollection.verticalSizeClass == .compact
        registerForTraitChanges([UITraitVerticalSizeClass.self]) {
            (editor: ThemeEditorViewController, _) in
            editor.preview.isCompact = editor.traitCollection.verticalSizeClass == .compact
        }
    }

    /// Catches up with a change made elsewhere. Edits made here are already
    /// shown, and reloading for them would reset a color well under the finger.
    private func themesChanged() {
        guard let saved = TerminalThemes.custom.first(where: { $0.id == theme.id }) else {
            close()
            return
        }
        let uses = TerminalThemes.appearances(using: theme.id)
        guard saved != theme || uses != shownUses else { return }

        theme = saved
        preview.theme = saved
        title = saved.title
        reload()
    }

    /// Closes the editor, for a theme that's gone.
    private func close() {
        guard let navigation = navigationController, navigation.viewControllers.contains(self)
        else { return }
        navigation.setViewControllers(
            navigation.viewControllers.filter { $0 !== self },
            animated: navigation.topViewController === self)
    }

    fileprivate override func makePinnedHeader() -> UIView? {
        insetPinnedHeader(preview)
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        shownUses = TerminalThemes.appearances(using: theme.id)
        let uses = TerminalThemes.Appearance.allCases.map { appearance in
            SettingsRow(
                id: "use-\(appearance)",
                title: "Use in \(appearance.title)",
                symbol: appearance.symbol,
                toggle: ToggleValue(
                    isOn: shownUses.contains(appearance),
                    commit: { [weak self] on in
                        guard let self else { return }
                        if on {
                            TerminalThemes.select(theme.id, for: appearance)
                        } else if TerminalThemes.selected(for: appearance).id == theme.id {
                            // Not if another window has since chosen a different theme.
                            TerminalThemes.select(nil, for: appearance)
                        }
                    }))
        }

        return [
            SettingsSection(
                header: nil,
                footer:
                    "Terminals using this theme change as it's edited.",
                rows: [
                    SettingsRow(
                        id: "name",
                        title: "Name",
                        symbol: "character.cursor.ibeam",
                        editable: EditableValue(
                            text: theme.name,
                            placeholder: "Untitled Theme",
                            capitalization: .words,
                            commit: { [weak self] in self?.rename($0) }))
                ] + uses),

            SettingsSection(header: "Text", footer: nil, rows: TerminalTheme.Role.text.map(row)),
            SettingsSection(
                header: "Colors", footer: nil, rows: TerminalTheme.Role.normal.map(row)),
            SettingsSection(
                header: "Bright Colors",
                footer: "Bold text in one of the colors above is drawn in its bright version.",
                rows: TerminalTheme.Role.bright.map(row)),

            SettingsSection(
                header: nil,
                footer: nil,
                rows: [
                    SettingsRow(
                        id: "delete",
                        title: "Delete Theme",
                        symbol: "trash",
                        select: { [weak self] in self?.confirmDeletion() },
                        isDestructive: true)
                ]),
        ]
    }

    private func row(for role: TerminalTheme.Role) -> SettingsRow {
        SettingsRow(
            id: "color-\(role.key)",
            title: role.title,
            color: ColorValue(
                color: theme[role].uiColor,
                commit: { [weak self] color in self?.set(role, to: color) }))
    }

    /// Not reloaded, which would rebuild the list under the picker as it's
    /// dragged.
    private func set(_ role: TerminalTheme.Role, to color: UIColor) {
        theme[role] = ThemeColor(color)
        save()
    }

    private func rename(_ name: String) {
        theme.name = name
        save()
        title = theme.title
    }

    /// Saves the theme, unless it was deleted in another window, which closes
    /// the editor.
    private func save() {
        guard TerminalThemes.update(theme) else {
            close()
            return
        }
        preview.theme = theme
    }

    private func confirmDeletion() {
        confirmDeletion(of: theme) { [weak self] in self?.close() }
    }

    @objc private func shareTheme(_ item: UIBarButtonItem) {
        share(theme, from: item)
    }
}

// MARK: - Security

/// What may reach across tctiSH's edges: programs in Linux reading the
/// clipboard, and Shortcuts running tctiSH's actions.
private final class SecuritySettingsViewController: SettingsListViewController {

    fileprivate override var isPage: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Security"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        [
            SettingsSection(
                header: "Clipboard",
                footer:
                    "Programs in Linux can ask for what's on the clipboard without you knowing, so this setting lets you control it. Copying from Linux to the clipboard always works.",
                rows: [
                    SettingsRow(
                        id: "allow-clipboard-read",
                        title: "Let Programs Read Clipboard",
                        symbol: "doc.on.clipboard",
                        toggle: ToggleValue(
                            isOn: AppSetting.allowClipboardRead.bool,
                            commit: { AppSetting.allowClipboardRead.set($0) }))
                ]),

            SettingsSection(
                header: "Shortcuts",
                footer:
                    "Shortcuts and Siri can run tctiSH's actions without opening tctiSH. Disable this setting to prevent them from executing.",
                rows: [
                    SettingsRow(
                        id: "allow-shortcut-actions",
                        title: "Let Shortcuts Run Actions",
                        symbol: "square.stack.3d.up",
                        toggle: ToggleValue(
                            isOn: AppSetting.allowShortcutActions.bool,
                            commit: { AppSetting.allowShortcutActions.set($0) }))
                ]),
        ]
    }
}

// MARK: - Compacting the disk

extension SettingsListViewController {

    /// Compact Disk, with the image's length and the space it takes up beside
    /// it, or how far it has got in the compaction process.
    fileprivate static func compactionRow(on screen: SettingsListViewController) -> SettingsRow {
        let symbol = "arrow.down.right.and.arrow.up.left"

        if case .running(let fraction) = DiskCompaction.state {
            return SettingsRow(
                id: "compact-disk",
                title: "Compacting…",
                detail: fraction.map { "\(Int($0 * 100))%" },
                symbol: symbol)
        }

        return SettingsRow(
            id: "compact-disk",
            title: "Compact Disk",
            detail: DiskCompaction.diskSizes.map {
                "\(QEMUInterface.bytes($0.length)) · \(QEMUInterface.bytes($0.onDisk)) on disk"
            },
            symbol: symbol,
            select: { [weak screen] in screen?.confirmCompaction() })
    }

    /// Keeps the row in step with a compaction as it goes.
    fileprivate func followCompaction() {
        observers.append(
            NotificationCenter.default.addObserver(
                forName: DiskCompaction.stateDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                self?.reload()
            })
    }
}

// MARK: - Switching backends

extension SettingsListViewController {

    /// Keeps a screen showing the vCPUs in step with them, as a change takes a
    /// moment to land.
    fileprivate func followVcpus() {
        observers.append(
            NotificationCenter.default.addObserver(
                forName: Vcpus.stateDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                self?.reload()
            })
    }

    /// Keeps a screen showing the backend in step with it, including after a
    /// spell in the background, when what changed may not have been drawn.
    fileprivate func followBackend() {
        for name in [
            Backend.stateDidChange, Backend.eventDidOccur,
            UIApplication.didBecomeActiveNotification,
        ] {
            observers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] _ in
                    self?.reload()
                })
        }
    }

    /// Asks before switching, as `askToSwitch(to:canceled:switched:)` does, and
    /// puts the switch back where it was if that's canceled.
    fileprivate func confirmSwitch(to target: Backend.Kind) {
        askToSwitch(
            to: target, canceled: { [weak self] in self?.reload() },
            switched: { [weak self] in
                // Out of the way, so that what the switch says -- the pills, the banner -- is seen.
                // Through the root's way out, which says if anything else changed needs a restart.
                let root =
                    self?.navigationController?.viewControllers.first as? SettingsViewController
                root?.done()
            })
    }
}

// MARK: - Debug tools

extension UIViewController {

    /// Shows an alert from this controller, or from whatever it is already
    /// showing.
    func showAlert(title: String, message: String) {
        var top: UIViewController = self
        while let presented = top.presentedViewController {
            top = presented
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        top.present(alert, animated: true)
    }

    /// Deletes one of the user's themes once the user agrees, then calls
    /// `deleted`.
    fileprivate func confirmDeletion(of theme: TerminalTheme, deleted: @escaping () -> Void) {
        let inUse = !TerminalThemes.appearances(using: theme.id).isEmpty
        confirm(
            title: "Delete Theme?",
            message: "'\(theme.title)' is deleted."
                + (inUse ? " Terminals using it go back to the default theme." : "")
                + " This can't be undone.",
            action: "Delete"
        ) {
            TerminalThemes.delete(theme.id)
            deleted()
        }
    }

    /// Adds the theme in `file` to the user's themes and returns it, or says
    /// why it couldn't and returns nil.
    fileprivate func importTheme(from file: URL) -> TerminalTheme? {
        do {
            return try TerminalThemes.importFile(at: file)
        } catch {
            Log.ui.warn("themes: couldn't import \(file.lastPathComponent): \(error)")
            showAlert(title: "Couldn't Import Theme", message: error.localizedDescription)
            return nil
        }
    }

    /// Asks before doing something that can't be taken back.
    func confirm(
        title: String, message: String, action: String, _ perform: @escaping () -> Void
    ) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: action, style: .destructive) { _ in perform() })
        present(alert, animated: true)
    }

    /// Says what compacting does and asks first: older saves go with the old
    /// image, and there's no taking that back.
    func confirmCompaction() {
        if let refusal = DiskCompaction.refusal {
            showAlert(title: "Can't Compact Disk Now", message: refusal)
            return
        }

        confirm(
            title: "Compact Disk?",
            message:
                "Linux keeps running while what it's using is copied into a fresh disk image, which then replaces the old one. Your session is saved again afterwards, and older saves are discarded.",
            action: "Compact"
        ) {
            DiskCompaction.start { outcome in
                Self.report(outcome)
            }
        }
    }

    /// Says how it went, over whatever is on screen by then: the settings may
    /// well have been closed while it ran.
    private static func report(_ outcome: QEMUInterface.Compaction) {
        guard let root = ViewController.active else { return }

        switch outcome {
        case .compacted(let before, let beforeOnDisk, let after, let withSave):
            let sizes =
                "The disk image was \(QEMUInterface.bytes(before)) (\(QEMUInterface.bytes(beforeOnDisk)) on disk), and compacted to \(QEMUInterface.bytes(after))."
            let session =
                withSave.map {
                    "Your session has been saved again, which brings it to \(QEMUInterface.bytes($0))."
                }
                ?? "Your session couldn't be saved again, so the next launch starts Linux afresh. Your files are kept."
            root.showAlert(title: "Disk Compacted", message: "\(sizes) \(session)")

        case .notDone(let reason):
            root.showAlert(
                title: "Couldn't Compact Disk",
                message: reason.prefix(1).uppercased() + reason.dropFirst() + ".")
        }
    }

    /// Asks before switching backends: a switch to JIT can mean a pause while
    /// it is prepared, and either way everything is translated again.
    func askToSwitch(
        to target: Backend.Kind, canceled: (() -> Void)? = nil, switched: (() -> Void)? = nil
    ) {
        let message =
            target == .native
            ? "Linux carries on where it is. Preparing JIT can pause tctiSH for a moment, and it needs the loopback."
            : "Linux carries on where it is, more slowly."

        let alert = UIAlertController(
            title: "Switch to \(target.name)?", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in canceled?() })
        alert.addAction(
            UIAlertAction(title: "Switch", style: .default) { _ in
                Backend.switchTo(target, asked: true)
                switched?()
            })
        present(alert, animated: true)
    }

    /// Shares `theme` as a `.tctheme` file, which Import Theme reads, from
    /// `item` or `view` on iPad.
    fileprivate func share(
        _ theme: TerminalTheme, from item: UIBarButtonItem? = nil, view: UIView? = nil
    ) {
        // A folder for each share, as a sheet in another window, or AirDrop, may still be sending
        // the last one. The system clears out tmp in time.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Themes", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(theme.fileName)

        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try theme.fileContents.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            Log.ui.warn("themes: couldn't write \(file.lastPathComponent): \(error)")
            showAlert(title: "Couldn't Share Theme", message: error.localizedDescription)
            return
        }

        share([file], from: item, view: view)
    }

    /// Offers files through the share sheet, anchored to `item` or `view` on
    /// iPad.
    fileprivate func share(_ files: [URL], from item: UIBarButtonItem?, view: UIView? = nil) {
        let existing = files.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else {
            showAlert(title: "Nothing to Share", message: "There are no log files yet.")
            return
        }

        let sheet = UIActivityViewController(activityItems: existing, applicationActivities: nil)
        if let item {
            sheet.popoverPresentationController?.barButtonItem = item
        } else if let view {
            sheet.popoverPresentationController?.sourceView = view
            sheet.popoverPresentationController?.sourceRect = view.bounds
        }
        present(sheet, animated: true)
    }
}

/// When something happened, for a row's detail.
private let debugTimeFormat: DateFormatter = {
    let format = DateFormatter()
    format.dateStyle = .medium
    format.timeStyle = .medium
    return format
}()

/// Tools for testing tctiSH itself, behind three taps on the Settings title.
private final class DebugToolsViewController: SettingsListViewController {

    /// Set while a removal is under way, so it can't be started twice.
    ///
    /// Static rather than per screen: a removal outlives the screen that
    /// started it if someone goes back, and one opened afresh mustn't offer to
    /// start another.
    private static var removing = false

    /// The Debug Tools screen on show, which is where a removal reports back.
    ///
    /// Not necessarily the one that started it, for the same reason.
    private static weak var onScreen: DebugToolsViewController?

    /// When a memory warning was last simulated, this process.
    private static var lastMemoryWarning: Date?

    /// Set while the direct route probe runs, so it can't be started twice.
    private static var probingDirectRoute = false

    /// The id of the direct trial running, if one is. Only one runs at a time,
    /// as it can wait on the device.
    private static var directTrial: String?

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Debug Tools"
        navigationItem.largeTitleDisplayMode = .never
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        Self.onScreen = self
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if Self.onScreen === self { Self.onScreen = nil }
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let hasPairingFile = JitPairingFile.exists

        return [
            SettingsSection(
                header: "JIT",
                footer: "Deleting the pairing file stops JIT being prepared from then on: the code "
                    + "cache can't grow under JIT, switching to JIT needs JIT Buffers already "
                    + "prepared, and the next launch asks for a new one.",
                rows: [
                    SettingsRow(
                        id: "jit-status",
                        title: "JIT Status",
                        symbol: "bolt",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(JitStatusViewController()) }),
                    SettingsRow(
                        id: "delete-pairing",
                        title: "Delete Pairing File",
                        detail: hasPairingFile ? nil : "None",
                        symbol: "key",
                        select: hasPairingFile
                            ? { [weak self] in self?.confirmPairingDeletion() } : nil),
                ]),

            SettingsSection(
                header: "Direct Route",
                footer:
                    "Direct Route Probe tries reaching this device's lockdown and RemotePairing "
                    + "services with no loopback. Start Direct Session tries using Direct Connect's "
                    + "Classic pairing file to reach CoreDeviceProxy.",
                rows: [
                    SettingsRow(
                        id: "direct-route-probe",
                        title: "Direct Route Probe",
                        detail: Self.probingDirectRoute ? "Probing…" : nil,
                        symbol: "point.3.connected.trianglepath.dotted",
                        select: Self.probingDirectRoute
                            ? nil : { [weak self] in self?.probeDirectRoute() }),
                    directTrialRow(
                        "direct-session", title: "Start Direct Session", symbol: "bolt.horizontal",
                        detail: DirectLockdown.hasPairing ? nil : "No Classic Pairing File",
                        trial: DirectLockdown.hasPairing ? DirectLockdown.startSession : nil),
                ]),

            SettingsSection(
                header: "TCTI",
                footer:
                    "RCG runs x86 instructions as single gadgets where possible, and everything else under plain TCTI. It applies at once "
                    + "under TCTI, and at the next switch to TCTI under JIT.",
                rows: [
                    SettingsRow(
                        id: "rcg",
                        title: "RCG",
                        symbol: "cpu",
                        toggle: ToggleValue(
                            isOn: AppSetting.rcg.bool,
                            commit: {
                                AppSetting.rcg.set($0)
                                Backend.rcgChanged()
                            }))
                ]),

            SettingsSection(
                header: "Developer Disk Image",
                footer:
                    "Uninstalls every DDI from this device and deletes tctiSH's downloaded copy, "
                    + "so the next launch has to fetch and mount one itself, and starts without JIT "
                    + "while it does. Rebooting isn't enough on its own: an installed DDI comes back "
                    + "at every boot.",
                rows: [
                    SettingsRow(
                        id: "remove-ddis",
                        title: "Remove All DDIs",
                        detail: Self.removing ? "Removing…" : nil,
                        symbol: "trash",
                        select: Self.removing ? nil : { [weak self] in self?.confirmRemoval() })
                ]),

            SettingsSection(
                header: "Virtual Machine",
                footer: "A simulated warning is the one UIKit posts under real pressure, so tctiSH "
                    + "responds as it would to that: any pending code cache expansion is called "
                    + "off, and a Dynamic cache above what a warning allows is shrunk. The "
                    + "system's pressure level is untouched.",
                rows: [
                    SettingsRow(
                        id: "saved-sessions",
                        title: "Saved Sessions",
                        symbol: "camera",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(SavedSessionsViewController()) }),
                    SettingsRow(
                        id: "memory-warning",
                        title: "Simulate Memory Warning",
                        detail: Self.lastMemoryWarning.map {
                            "Sent \(DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium))"
                        },
                        symbol: "memorychip",
                        select: { [weak self] in self?.simulateMemoryWarning() }),
                ]),

            SettingsSection(
                header: "Code Cache",
                footer: "Shrink Now hands a Dynamic cache back down to its first step, as memory "
                    + "pressure would. Grow Now climbs one step, as when the cache fills, without "
                    + "the countdown. Under JIT on newer devices growing means a pause.",
                rows: [
                    SettingsRow(
                        id: "shrink-code-cache",
                        title: "Shrink Now",
                        symbol: "arrow.down.right.and.arrow.up.left",
                        select: { [weak self] in
                            self?.codeCacheAction(CodeCacheMonitor.debugShrink(), "Shrink")
                        }),
                    SettingsRow(
                        id: "grow-code-cache",
                        title: "Grow Now",
                        symbol: "arrow.up.left.and.arrow.down.right",
                        select: { [weak self] in
                            self?.codeCacheAction(CodeCacheMonitor.debugGrow(), "Grow")
                        }),
                ]),

            SettingsSection(
                header: nil,
                footer: nil,
                rows: [
                    SettingsRow(
                        id: "logs",
                        title: "Logs",
                        symbol: "doc.text",
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(LogsViewController()) })
                ]),
        ]
    }

    // MARK: Direct route

    /// Runs the direct route probe, then shows its report on whichever Debug
    /// Tools screen is up by then.
    private func probeDirectRoute() {
        Self.probingDirectRoute = true
        reload()

        DispatchQueue.global(qos: .userInitiated).async {
            DirectRouteProbe.run()

            DispatchQueue.main.async {
                Self.probingDirectRoute = false
                guard let screen = Self.onScreen else { return }
                screen.reload()

                let report = DirectRouteProbe.reportURL
                screen.push(
                    LogViewerViewController(
                        title: "Direct Route", parts: [(heading: "direct route", file: report)],
                        files: [report]))
            }
        }
    }

    /// A row that runs a `DirectLockdown` trial, or nil `trial` while it can't
    /// run.
    private func directTrialRow(
        _ id: String, title: String, symbol: String, detail: String? = nil,
        trial: (() throws -> String)?
    ) -> SettingsRow {
        let isRunning = Self.directTrial == id
        let canStart = trial != nil && Self.directTrial == nil
        return SettingsRow(
            id: id,
            title: title,
            detail: isRunning ? "Working…" : detail,
            symbol: symbol,
            select: canStart
                ? { [weak self] in
                    guard let trial else { return }
                    self?.runDirectTrial(id, title: title, trial: trial)
                } : nil)
    }

    /// Runs a trial off the main thread, then says how it went on whichever
    /// Debug Tools screen is up by then.
    private func runDirectTrial(_ id: String, title: String, trial: @escaping () throws -> String) {
        Self.directTrial = id
        reload()

        DispatchQueue.global(qos: .userInitiated).async {
            let message: String
            do {
                message = try trial()
            } catch {
                message = "\(error)"
                Log.network.warn("direct: \(title) failed: \(error)")
            }

            DispatchQueue.main.async {
                Self.directTrial = nil
                guard let screen = Self.onScreen else { return }
                screen.reload()
                screen.showAlert(title: title, message: message)
            }
        }
    }

    // MARK: Pairing file

    private func confirmPairingDeletion() {
        confirm(
            title: "Delete Pairing File?",
            message: "JIT keeps working until tctiSH is closed. The next launch runs without it, "
                + "and asks for a new pairing file.",
            action: "Delete"
        ) { [weak self] in
            do {
                try FileManager.default.removeItem(at: JitPairingFile.url)
                Log.fs.note("debug: deleted the pairing file")
            } catch {
                self?.showAlert(
                    title: "Couldn't Delete Pairing File", message: error.localizedDescription)
            }

            self?.reload()
        }
    }

    // MARK: Memory

    private func simulateMemoryWarning() {
        Log.ui.note("debug: simulating a memory warning")
        NotificationCenter.default.post(
            name: UIApplication.didReceiveMemoryWarningNotification, object: UIApplication.shared)

        Self.lastMemoryWarning = Date()
        reload()
    }

    // MARK: Code cache

    /// Says why a code cache action didn't happen, if it didn't. What it did is
    /// in the log and on the status pill.
    private func codeCacheAction(_ refusal: String?, _ verb: String) {
        guard let refusal else { return }
        showAlert(title: "Couldn't \(verb)", message: refusal)
    }

    // MARK: Removing DDIs

    private func confirmRemoval() {
        confirm(
            title: "Remove All DDIs?",
            message: "JIT keeps working until tctiSH is closed, though the code cache can't grow "
                + "any further. The launch after that starts without JIT, while the DDI is "
                + "downloaded and mounted again.",
            action: "Remove"
        ) { [weak self] in
            self?.removeAll()
        }
    }

    private func removeAll() {
        // Removing goes the same way as JIT, so it needs the same pairing file.
        guard JitPairingFile.exists || DirectLockdown.hasPairing else {
            showAlert(
                title: "No Pairing File", message: "Removing a DDI needs the pairing file JIT uses."
            )
            return
        }

        Self.removing = true
        reload()

        // The fallback for reporting, if nobody is on a Debug Tools screen by the time this
        // finishes but the settings sheet is still up.
        weak let sheet = navigationController

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome =
                JitRoute.current().map(DdiPreparation.removeAll)
                ?? .failed("No pairing file for the way JIT reaches the device.")

            DispatchQueue.main.async {
                Self.removing = false
                Self.onScreen?.reload()

                let (title, message) =
                    switch outcome {
                    case .removed(let message): ("DDIs Removed", message)
                    case .failed(let reason): ("Couldn't Remove DDIs", reason)
                    }

                // With the sheet gone too there is nobody to tell, and the outcome is in the log.
                guard let presenter = Self.onScreen ?? sheet, presenter.viewIfLoaded?.window != nil
                else {
                    return
                }

                presenter.showAlert(title: title, message: message)
            }
        }
    }
}

// MARK: - Debug tools: JIT status

/// Everything JIT depends on, checked afresh each time the screen appears.
private final class JitStatusViewController: SettingsListViewController {

    /// What the checks that need the device found, or nil while they run.
    private struct DeviceChecks {
        var route: String
        var tunnel: String
        var ddi: String
    }

    private var checks: DeviceChecks?
    private var checking = false

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "JIT Status"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.check() })

        followBackend()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        check()
    }

    /// Runs the checks that go to the device. Both can take seconds, the tunnel
    /// probe's timeout especially, so off the main thread.
    private func check() {
        guard !checking else { return }
        checking = true
        checks = nil
        reload()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let direct = JitRoute.direct()
            let probe = TunnelProbe.probeAndReport()

            let tunnel: String
            switch probe {
            case .available(let elapsed):
                tunnel = String(format: "Connected (%.0f ms)", elapsed * 1000)
            case .notAnswering:
                tunnel = "Not answering"
            case .unavailable:
                tunnel = "Not connected"
            }

            // The route JIT would take now, which the DDI check goes by.
            let route = direct ?? (probe.isAvailable ? JitRoute.loopback() : nil)
            let routeName =
                direct.flatMap { $0.directAddress.map { "Direct Connect (\($0))" } }
                ?? (route == nil ? "None" : "Loopback")

            let ddi: String
            if let route {
                do {
                    ddi = try DdiPreparation.isMounted(route: route) ? "Mounted" : "Not mounted"
                } catch {
                    ddi = "Unknown: \(error.localizedDescription)"
                }
            } else if !probe.isAvailable {
                ddi = "Unknown: no tunnel"
            } else {
                ddi = "Unknown: no pairing file"
            }

            DispatchQueue.main.async {
                self?.checks = DeviceChecks(route: routeName, tunnel: tunnel, ddi: ddi)
                self?.checking = false
                self?.reload()
            }
        }
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let cache: String
        switch DdiPreparation.cacheState {
        case .complete: cache = "Complete"
        case .partial: cache = "Partial"
        case .none: cache = "None"
        }

        let running = Backend.current

        return [
            SettingsSection(
                header: "This Launch",
                footer: nil,
                rows: [
                    SettingsRow(
                        id: "outcome",
                        title: "At Launch",
                        detail: JitEnablement.outcome?.status.message ?? "Deciding…"),
                    SettingsRow(
                        id: "mode",
                        title: "Execution Mode",
                        detail: SettingsViewController.label(
                            SettingsViewController.jitOptions, for: .jitMode)),
                ]),

            SettingsSection(
                header: "Now",
                footer:
                    "Running with JIT switches the VM between JIT and TCTI. Release JIT Buffers "
                    + "gives native code's memory back while running with TCTI, as Flush JIT "
                    + "Buffers does after every switch; switching back to JIT then prepares it "
                    + "again.",
                rows: SettingsViewController.backendRows(on: self) + [
                    SettingsRow(
                        id: "native-buffer",
                        title: "JIT Buffers",
                        detail: Backend.nativePrepared ? "Prepared" : "Not prepared"),
                    SettingsRow(
                        id: "switches",
                        title: "Switches",
                        detail: "\(qemu_backend_switches())"),
                    SettingsRow(
                        id: "release-native",
                        title: "Release JIT Buffers",
                        symbol: "arrow.3.trianglepath",
                        select: running == .tcti && Backend.nativePrepared
                            ? { Backend.releaseNative() } : nil),
                ]),

            SettingsSection(
                header: "Requirements",
                footer: "JIT needs the loopback for a tunnel to the device, the pairing file "
                    + "to authenticate it, and a mounted DDI for the debugger.",
                rows: [
                    SettingsRow(
                        id: "txm", title: "TXM", detail: TxmPresence.current.description.capitalized
                    ),
                    SettingsRow(
                        id: "route", title: "Route", detail: checks?.route ?? "Checking…"),
                    SettingsRow(
                        id: "tunnel", title: "Loopback", detail: checks?.tunnel ?? "Checking…"),
                    SettingsRow(
                        id: "pairing",
                        title: "Pairing File",
                        detail: JitPairingFile.exists ? "Present" : "Missing"),
                    SettingsRow(id: "ddi", title: "DDI", detail: checks?.ddi ?? "Checking…"),
                    SettingsRow(id: "cache", title: "Downloaded DDI", detail: cache),
                ]),
        ]
    }
}

// MARK: - System info

/// The app, the device, its CPU and the features QEMU looks for; see
/// `SystemInfo`.
///
/// Opening it also writes the report to the log, so it can be read off a device
/// with the rest of the log.
private final class SystemInfoViewController: SettingsListViewController {

    private var info = SystemInfo.gather()

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "System Info"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in self?.shareReport() })

        Log.ui.note("settings: system info\n\(info.text)")
    }

    override func viewWillAppear(_ animated: Bool) {
        info = SystemInfo.gather()
        super.viewWillAppear(animated)
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        info.sections.map { section in
            SettingsSection(
                header: section.title,
                footer: nil,
                rows: section.rows.map { row in
                    SettingsRow(
                        id: "\(section.title)-\(row.label)", title: row.label, detail: row.value)
                })
        }
    }

    private func shareReport() {
        let sheet = UIActivityViewController(
            activityItems: [info.text], applicationActivities: nil)
        sheet.popoverPresentationController?.barButtonItem = navigationItem.rightBarButtonItem
        present(sheet, animated: true)
    }
}

// MARK: - Debug tools: saved sessions

/// Each disk's saved session, and the snapshots on the one that's running.
private final class SavedSessionsViewController: SettingsListViewController {

    /// The running disk's snapshots, or nil while they're being listed.
    private var snapshots: [String]?

    /// Set when the monitor didn't answer.
    private var listingFailed = false

    /// Which listing is the latest. Two can be in flight, from a refresh
    /// straight after a delete, and the one asked first can answer last.
    private var listing = 0

    private var qemu: QEMUInterface? {
        (UIApplication.shared.delegate as? AppDelegate)?.qemu
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Saved Sessions"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            primaryAction: UIAction { [weak self] _ in self?.listSnapshots() })
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        listSnapshots()
    }

    /// Asks the monitor, which can take seconds, so off the main thread.
    private func listSnapshots() {
        guard let qemu else { return }

        snapshots = nil
        listingFailed = false
        listing += 1
        reload()

        let asked = listing

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tags = qemu.snapshotsOnRunningDisk()

            DispatchQueue.main.async {
                guard let self, self.listing == asked else { return }

                self.snapshots = tags ?? []
                self.listingFailed = tags == nil
                self.reload()
            }
        }
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        guard let qemu else {
            return [
                SettingsSection(
                    header: nil,
                    footer: nil,
                    rows: [SettingsRow(id: "no-vm", title: "The VM isn't running")])
            ]
        }

        let sessions = qemu.savedSessions()
        var sections = sessions.map(section(for:))

        if let running = sessions.first(where: \.isRunning) {
            sections.append(snapshotSection(for: running))
        }

        let lastSaved = QEMUInterface.lastSavedAt
        let lastFailed = QEMUInterface.lastSaveFailedAt

        // Whichever happened later. A save that ran out of time and then finished anyway only
        // records its success, so this doesn't call that one a failure.
        let lastAttempt: String
        if let lastFailed, lastSaved.map({ lastFailed > $0 }) ?? true {
            lastAttempt = "Failed \(debugTimeFormat.string(from: lastFailed))"
        } else {
            lastAttempt = lastSaved == nil ? "–" : "Succeeded"
        }

        sections.append(
            SettingsSection(
                header: "Saving",
                footer: "A saved session is resumed only if the machine that saved it had this "
                    + "stamp, which is what the next launch will build: "
                    + QEMUInterface.wantedStamp,
                rows: [
                    SettingsRow(
                        id: "last-saved",
                        title: "Last Saved",
                        detail: lastSaved.map { debugTimeFormat.string(from: $0) } ?? "Never"),
                    SettingsRow(
                        id: "last-attempt",
                        title: "Last Attempt",
                        detail: lastAttempt),
                ]))

        return sections
    }

    private func section(for session: QEMUInterface.SavedSession) -> SettingsSection {
        let hasSession = !session.tag.isEmpty

        let machine: String
        if !hasSession {
            machine = "–"
        } else if session.stampMatches {
            machine = "Matches"
        } else {
            machine = session.stamp.isEmpty ? "Unstamped" : "Different"
        }

        var notes: [String] = []
        if hasSession && !session.stampMatches {
            notes.append(
                session.stamp.isEmpty
                    ? "Saved before stamps were recorded, so it won't be resumed."
                    : "Saved as \(session.stamp), so it won't be resumed.")
        }
        if session.isRunning {
            notes.append("Leaving tctiSH saves this disk's session again, replacing this one.")
        }

        var rows = [
            SettingsRow(
                id: "session-\(session.disk)",
                title: "Saved Session",
                detail: hasSession ? session.tag : "None"),
            SettingsRow(id: "machine-\(session.disk)", title: "Machine", detail: machine),
        ]

        if hasSession {
            rows.append(
                SettingsRow(
                    id: "forget-\(session.disk)",
                    title: "Forget Saved Session",
                    symbol: "xmark.circle",
                    select: { [weak self] in self?.confirmForgetting(session.disk) }))
        }

        return SettingsSection(
            header: session.isRunning ? "\(session.disk) (running)" : session.disk,
            footer: notes.isEmpty ? nil : notes.joined(separator: " "),
            rows: rows)
    }

    private func snapshotSection(for running: QEMUInterface.SavedSession) -> SettingsSection {
        let rows: [SettingsRow]

        if let snapshots, !listingFailed {
            rows =
                snapshots.isEmpty
                ? [SettingsRow(id: "snapshots-none", title: "None")]
                : snapshots.map { tag in
                    SettingsRow(
                        id: "snapshot-\(tag)",
                        title: tag,
                        detail: tag == running.tag ? "Saved session" : nil,
                        select: { [weak self] in
                            self?.confirmDeleting(tag, onRunningDisk: running.disk)
                        })
                }
        } else {
            let title = listingFailed ? "The monitor didn't answer" : "Checking…"
            rows = [SettingsRow(id: "snapshots-pending", title: title)]
        }

        return SettingsSection(
            header: "Snapshots on \(running.disk)",
            footer: "Tap one to delete it.",
            rows: rows)
    }

    private func confirmForgetting(_ disk: String) {
        confirm(
            title: "Forget Saved Session?",
            message: "The next launch on '\(disk)' cold boots. The snapshot stays on the disk.",
            action: "Forget"
        ) { [weak self] in
            if let failure = self?.qemu?.forgetSavedSession(disk: disk) {
                self?.showAlert(title: "Couldn't Forget Saved Session", message: failure)
            }
            self?.reload()
        }
    }

    private func confirmDeleting(_ tag: String, onRunningDisk disk: String) {
        guard let qemu else { return }

        confirm(
            title: "Delete Snapshot?",
            message: "'\(tag)' is removed from '\(disk)'. If it's the saved session, the next "
                + "launch cold boots unless tctiSH saves again first.",
            action: "Delete"
        ) { [weak self] in
            DispatchQueue.global(qos: .userInitiated).async {
                let failure = qemu.deleteSnapshot(tag, onRunningDisk: disk)

                DispatchQueue.main.async {
                    if let failure {
                        self?.showAlert(title: "Couldn't Delete Snapshot", message: failure)
                    }
                    self?.listSnapshots()
                }
            }
        }
    }
}

// MARK: - Debug tools: logs

/// The launches whose logs are kept.
private final class LogsViewController: SettingsListViewController {

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Logs"
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in self?.shareAll() })
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var sections: [SettingsSection] = []
        sections.append(
            SettingsSection(
                header: nil,
                footer: "The last few launches. Each has tctiSH's log, and whatever was "
                    + "written to stderr, which is where QEMU says why it stopped. Stderr isn't "
                    + "captured when Xcode launched tctiSH, as its console is reading it.",
                rows: LogFile.launches().map { launch in
                    SettingsRow(
                        id: "launch-\(launch.log.lastPathComponent)",
                        title: debugTimeFormat.string(from: launch.started),
                        detail: launch.isCurrent
                            ? "This launch"
                            : (Self.hasOutput(launch.stderr) ? "Has stderr" : nil),
                        accessory: .disclosure,
                        select: { [weak self] in self?.push(LogViewerViewController(launch: launch))
                        })
                }))

        #if TCTISH_TUNNEL
            if let tunnelLog = Self.tunnelLog {
                sections.append(
                    SettingsSection(
                        header: nil,
                        footer: "The bundled tunnel runs separately from tctiSH, so it keeps a "
                            + "single log rather than one per launch.",
                        rows: [
                            SettingsRow(
                                id: "tunnel-log",
                                title: "Bundled Tunnel",
                                accessory: .disclosure,
                                select: { [weak self] in
                                    self?.push(
                                        LogViewerViewController(
                                            title: "Bundled Tunnel",
                                            parts: [(heading: "tunnel", file: tunnelLog)],
                                            files: Self.existing(tunnelLog)))
                                })
                        ]))
            }
        #endif

        return sections
    }

    #if TCTISH_TUNNEL
        /// The bundled tunnel's log, or nil if the app group can't be reached.
        private static var tunnelLog: URL? {
            TunnelLogFile.url(forApp: Bundle.main.bundleIdentifier ?? "io.ara.tctiSH")
        }
    #endif

    /// Those of a log's parts that exist, the older first.
    private static func existing(_ file: URL) -> [URL] {
        [LogFile.older(file), file].filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Whether either part of `file` has anything in it.
    private static func hasOutput(_ file: URL) -> Bool {
        [file, LogFile.older(file)].contains { part in
            let size =
                (try? FileManager.default.attributesOfItem(atPath: part.path))?[.size] as? Int
            return (size ?? 0) > 0
        }
    }

    private func shareAll() {
        var files = LogFile.launches().flatMap(\.files)
        #if TCTISH_TUNNEL
            files += Self.tunnelLog.map(Self.existing) ?? []
        #endif
        share(files, from: navigationItem.rightBarButtonItem)
    }
}

/// Log files as text, each under a heading: one launch's log and stderr, or the
/// bundled tunnel's log.
private final class LogViewerViewController: UIViewController {

    /// A file, and the heading it is shown under.
    typealias Part = (heading: String, file: URL)

    private let screenTitle: String
    private let parts: [Part]

    /// What sharing sends: every file the parts have, older ones included.
    private let files: [URL]

    private let textView = UITextView()

    init(title: String, parts: [Part], files: [URL]) {
        screenTitle = title
        self.parts = parts
        self.files = files
        super.init(nibName: nil, bundle: nil)
    }

    convenience init(launch: LogFile.Launch) {
        self.init(
            title: launch.isCurrent ? "This Launch" : debugTimeFormat.string(from: launch.started),
            parts: [
                (heading: "tctiSH", file: launch.log), (heading: "stderr", file: launch.stderr),
            ],
            files: launch.files)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these screens are built in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = screenTitle
        navigationItem.largeTitleDisplayMode = .never
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "square.and.arrow.up"),
            primaryAction: UIAction { [weak self] _ in self?.shareFiles() })

        view.backgroundColor = .systemBackground

        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.alwaysBounceVertical = true
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(textView)

        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        textView.text = parts.map { Self.titled($0.heading, contents: $0.file) }
            .joined(separator: "\n\n")

        // The end is where a launch that went wrong says so.
        textView.layoutIfNeeded()
        textView.scrollRangeToVisible(NSRange(location: textView.text.utf16.count, length: 0))
    }

    /// How much of each file is shown. A text view slows to a crawl well before
    /// a file reaches its cap, and sharing has the whole of it.
    private static let shownBytes = 256 << 10

    /// A file's text under a heading, its older part first if it was rotated.
    private static func titled(_ title: String, contents file: URL) -> String {
        let parts = [LogFile.older(file), file].compactMap { try? Data(contentsOf: $0) }
        guard !parts.isEmpty else { return "── \(title) ──\n(not captured)" }

        let whole = parts.reduce(Data(), +)
        let dropped = whole.count > shownBytes

        // Decoding repairs a character split at the cut, rather than failing on it.
        let text = String(decoding: whole.suffix(shownBytes), as: UTF8.self)

        // A rotated file is past its cap, which is well past this, so this covers rotation too.
        let note =
            dropped
            ? "(earlier output isn't shown here; share the files for all that was kept)\n" : ""

        return "── \(title) ──\n\(note)\(text.isEmpty ? "(empty)" : text)"
    }

    private func shareFiles() {
        share(files, from: navigationItem.rightBarButtonItem)
    }
}

// MARK: - vCPUs

/// How many vCPUs Linux has in the foreground.
private final class VcpuCountViewController: SettingsListViewController {

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "vCPUs"
        navigationItem.largeTitleDisplayMode = .never
        followVcpus()
    }

    /// What Linux has now, while that isn't what is chosen.
    private static var presentFooter: String? {
        guard let present = Vcpus.present, present != Vcpus.wanted else { return nil }
        if Vcpus.isChanging {
            return "Linux has \(present) now, and is being given \(Vcpus.wanted)."
        }
        if present > Vcpus.wanted {
            return "Linux has \(present) now. Any it hasn't let go of yet, it will when it's "
                + "done with them."
        }
        return "Linux has \(present) now. The rest will be plugged in once Linux has let go of "
            + "one it was asked to give back."
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let clusters = Vcpus.coreClusters.map {
            " This device has \($0.performance) performance and \($0.efficiency) efficiency cores."
        }

        return [
            SettingsSection(
                header: "In the Foreground",
                footer: "One vCPU for each of this device's cores at most, since more would only "
                    + "wait for one.\(clusters ?? "") A change applies straight away, and Linux "
                    + "carries on throughout."
                    + (Self.presentFooter.map { "\n\n" + $0 } ?? ""),
                rows: (1...Vcpus.maximum).map { count in
                    SettingsRow(
                        id: "vcpus-\(count)",
                        title: count == 1 ? "1 vCPU" : "\(count) vCPUs",
                        accessory: .option(chosen: count == Vcpus.foreground),
                        select: { [weak self] in
                            Vcpus.foreground = count
                            self?.popToPage()
                        })
                })
        ]
    }
}

// MARK: - Guest RAM

/// Picks how much RAM the guest gets.
private final class VmMemoryViewController: SettingsListViewController {

    /// Says what the boundary allows for, and what it would be otherwise.
    ///
    /// The code cache is only resident up front when it is blessed, so the two
    /// arrangements can put this boundary several rungs apart. Naming both
    /// stops the screen reading as though the device were simply smaller than
    /// it is.
    private static var ceilingFooter: String? {
        let blessed = VmMemory.recommendedCeiling(blessed: true)
        let unblessed = VmMemory.recommendedCeiling(blessed: false)

        guard blessed != unblessed else { return nil }

        if CodeCache.blessingExpected {
            return "Allows for the code cache, which JIT prepares in full before Linux starts. "
                + "With JIT off that memory isn't taken up front, and up to "
                + "\(Mebibytes.describe(unblessed)) would be safe."
        }

        return "JIT isn't in use. With JIT "
            + "it is prepared in full before Linux starts, which would bring this down to "
            + "\(Mebibytes.describe(blessed))."
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "VM Memory"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        var sections = [
            SettingsSection(
                header: "Recommended for this device",
                footer: Self.ceilingFooter,
                rows: VmMemory.recommended.map { size in
                    SettingsRow(
                        id: "size-\(size)",
                        title: Mebibytes.describe(size),
                        accessory: .option(chosen: size == VmMemory.selected),
                        select: { [weak self] in
                            VmMemory.selected = size
                            self?.popToPage()
                        })
                })
        ]

        // A device large enough that every amount we offer is recommended has nothing to put behind
        // an overflow, and an empty screen at the end of a disclosure is worse than no disclosure
        // at all.
        let beyond = VmMemory.beyondRecommended
        guard !beyond.isEmpty else { return sections }

        sections.append(
            SettingsSection(
                header: nil,
                footer: "Amounts above \(Mebibytes.describe(VmMemory.recommendedCeiling)) are "
                    + "more than this device can comfortably spare, allowing for iOS, tctiSH "
                    + "itself, and the code cache. They may result in the app being killed.",
                rows: [
                    SettingsRow(
                        id: "overflow",
                        title: "Higher Amounts",
                        detail: beyond.contains(VmMemory.selected)
                            ? Mebibytes.describe(VmMemory.selected) : nil,
                        symbol: "exclamationmark.triangle",
                        accessory: beyond.contains(VmMemory.selected)
                            ? .selectedDisclosure : .disclosure,
                        select: { [weak self] in
                            self?.push(VmMemoryOverflowViewController())
                        })
                ]))

        return sections
    }
}

/// The amounts that are on offer but not advisable.
private final class VmMemoryOverflowViewController: SettingsListViewController {

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Higher Amounts"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        [
            SettingsSection(
                header: "May Crash",
                footer: "iOS kills apps that ask for more memory than it can provide. "
                    + "Anything here is beyond what this device is expected to allow, so tctiSH "
                    + "may be terminated without warning in use.",
                rows: VmMemory.beyondRecommended.map { size in
                    SettingsRow(
                        id: "size-\(size)",
                        title: Mebibytes.describe(size),
                        accessory: .option(chosen: size == VmMemory.selected),
                        select: { [weak self] in
                            VmMemory.selected = size
                            self?.popToPage()
                        })
                })
        ]
    }
}

// MARK: - Code cache

/// Picks how the code cache is sized.
private final class CodeCacheViewController: SettingsListViewController {

    override func viewDidLoad() {
        super.viewDidLoad()

        title = "Code Cache"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let mode = CodeCache.mode

        return [
            SettingsSection(
                header: nil,
                footer: "A bigger cache means less re-translation, whether Linux runs under JIT "
                    + "or through the interpreter. Under JIT tctiSH must also prepare every page "
                    + "before Linux starts, so a bigger cache then means a longer launch and "
                    + "that much of this device's memory held for the whole session; without JIT "
                    + "it costs only what gets used.",
                rows: [
                    SettingsRow(
                        id: "fixed",
                        title: "Fixed",
                        detail: mode == .fixed ? CodeCache.summary : nil,
                        accessory: mode == .fixed ? .selectedDisclosure : .disclosure,
                        select: { [weak self] in self?.pushLadder(for: .fixed) }),
                    SettingsRow(
                        id: "dynamic",
                        title: "Dynamic",
                        detail: mode == .dynamic ? CodeCache.summary : nil,
                        accessory: mode == .dynamic ? .selectedDisclosure : .disclosure,
                        select: { [weak self] in self?.pushLadder(for: .dynamic) }),
                ]),
            offersSection,
            notificationsSection,
        ].compactMap { $0 }
    }

    private func pushLadder(for mode: CodeCache.Mode) {
        push(CodeCacheSizeViewController(mode: mode))
    }

    /// The per-session switch for whether expansions are offered at all.
    ///
    /// Only shown under Dynamic, because nothing else ever grows. Its value
    /// lives in the monitor rather than in defaults: it is about this session,
    /// and it comes back on by itself at the next launch.
    fileprivate var offersSection: SettingsSection? {
        guard CodeCache.mode == .dynamic else { return nil }

        return SettingsSection(
            header: nil,
            footer: "Stopping an expansion turns this off, so you are not asked again while you "
                + "are busy. It comes back on the next time tctiSH starts, or right away if you toggle it here.",
            rows: [
                SettingsRow(
                    id: "cache-offers",
                    title: "Offer To Grow",
                    toggle: ToggleValue(
                        isOn: CodeCacheMonitor.offersEnabled,
                        commit: { CodeCacheMonitor.offersEnabled = $0 }))
            ])
    }

    /// The notifications switch, and what turning it off actually does.
    fileprivate var notificationsSection: SettingsSection {
        SettingsSection(
            header: nil,
            footer: "Before growing the cache tctiSH shows a short countdown you can tap to "
                + "stop, and says so afterwards when it grows or gives memory back under "
                + "pressure. With this off it does all of that silently.",
            rows: [
                SettingsRow(
                    id: "cache-notifications",
                    title: "Size Notifications",
                    toggle: ToggleValue(
                        isOn: AppSetting.codeCacheNotifications.bool,
                        commit: { AppSetting.codeCacheNotifications.set($0) }))
            ])
    }
}

/// The size ladder behind Dynamic and Fixed.
///
/// One screen for both, because they choose the same number -- how large the
/// cache may ever get -- and differ only in when it is paid for.
private final class CodeCacheSizeViewController: SettingsListViewController {

    private let mode: CodeCache.Mode

    init(mode: CodeCache.Mode) {
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used; these screens are built in code")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        title = mode == .dynamic ? "Dynamic" : "Fixed"
        navigationItem.largeTitleDisplayMode = .never
    }

    fileprivate override func buildSections() -> [SettingsSection] {
        let chosen = CodeCache.mode == mode ? CodeCache.chosenCeiling : nil
        let isCurrent = CodeCache.mode == mode

        // Auto first, and in both modes: it is a size like any other -- the one QEMU would have
        // picked -- and the only reason it used to sit a level up was that it had been mistaken for
        // a third way of paying for the cache.
        var rows = [
            SettingsRow(
                id: "auto",
                title: "Auto",
                detail: Mebibytes.describe(CodeCache.autoSize),
                accessory: .option(chosen: isCurrent && chosen == nil),
                select: { [weak self] in self?.choose(nil) })
        ]

        rows += CodeCache.sizes.map { size in
            SettingsRow(
                id: "size-\(size)",
                title: Mebibytes.describe(size),
                accessory: .option(chosen: isCurrent && chosen == size),
                select: { [weak self] in self?.choose(size) })
        }

        return [
            SettingsSection(
                header: mode == .dynamic ? "Grow Up To" : "Cache Size",
                footer: footerText,
                rows: rows)
        ]
    }

    /// Takes this screen's mode and the size just tapped, together.
    ///
    /// Both at once, because they are one decision: arriving here is already a
    /// choice of mode, and leaving without recording it would put someone on a
    /// Fixed screen while the cache stayed Dynamic.
    private func choose(_ size: Int?) {
        CodeCache.mode = mode
        CodeCache.chosenCeiling = size
        popToPage()
    }

    /// The ladder, written out, so the steps are not a surprise.
    private static var ladderText: String {
        CodeCache.growthLadder.dropFirst().map(Mebibytes.describe).joined(separator: ", ")
    }

    private var footerText: String {
        switch mode {
        case .dynamic:
            let start: String = Mebibytes.describe(CodeCache.dynamicInitial)
            let steps: String = Self.ladderText

            // Built in pieces rather than one concatenation: the type checker gives up on a long
            // enough chain of interpolated strings, and says so as a compile error.
            let opening: String = "Starts at \(start), then doubles as it fills -- \(steps) -- "
            let stopping: String =
                "up to the limit chosen here."
            let tcti: String =
                " Without JIT the whole cache is there from the start."

            return opening + stopping + tcti

        case .fixed:
            return "Prepared in full before Linux starts, every time."
        }
    }
}
