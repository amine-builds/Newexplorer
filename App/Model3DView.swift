import UIKit
import SceneKit
import simd
import SceneKit.ModelIO
import ModelIO

// What the 3D view shows: a model read by Newexplorer (STL, 3MF, STEP, IGES, DXF), or a scene from Apple's Model I/O (OBJ).
enum Model3DContent {
    case mesh(Model3D)
    case scene(SCNScene)
}

enum Model3DFile {
    static func handles(_ name: String) -> Bool {
        CADReader.handles(name) || ["stl", "obj", "3mf"].contains((name as NSString).pathExtension.lowercased())
    }

    static func load(_ url: URL, cancellation: CADCancellation? = nil) throws -> Model3DContent {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if size > 500_000_000 { throw ExplorerError("This 3D file is too big to show (over 500 MB).", why: .tooLarge) }
        var model = Model3D()
        switch url.pathExtension.lowercased() {
        case "stl":
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            let positions = try STLReader.read(data)
            model.surfaces = [Model3D.Surface(positions: positions, ink: nil)]
        case "3mf":
            model.surfaces = try ThreeMFReader.read(url)
        case "step", "stp", "iges", "igs":
            // Reading a CAD file takes several times its size in memory.
            if size > 200_000_000 { throw ExplorerError("This CAD file is too big to show (over 200 MB).", why: .tooLarge) }
            model = try CADReader.read(url, cancellation: cancellation)
        default:
            let scene = try objScene(url)
            return .scene(scene)
        }
        guard !model.isEmpty else { throw ExplorerError("This file has no shapes to show.", why: .damaged) }
        return .mesh(model)
    }

    // OBJ through Model I/O, with its materials and textures when their files are next to it.
    private static func objScene(_ url: URL) throws -> SCNScene {
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        for object in asset.childObjects(of: MDLMesh.self) {
            guard let mesh = object as? MDLMesh else { continue }
            if mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal) == nil {
                mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
            }
        }
        let scene = SCNScene(mdlAsset: asset)
        var hasGeometry = false
        scene.rootNode.enumerateHierarchy { node, stop in
            if node.geometry != nil {
                hasGeometry = true
                stop.pointee = true
            }
        }
        guard hasGeometry else { throw ExplorerError("This OBJ file has no shapes to show.", why: .damaged) }
        return scene
    }
}

enum Model3DCameraPreset: String, CaseIterable {
    case iso = "Isometric (Fit)"
    case top = "Top"
    case front = "Front"
    case right = "Right"
    case left = "Left"
    case back = "Back"
    case bottom = "Bottom"
}

enum SectionCutAxis: Int, CaseIterable {
    case off = 0
    case x = 1
    case y = 2
    case z = 3

    var title: String {
        switch self {
        case .off: return "Off"
        case .x: return "X Axis"
        case .y: return "Y Axis"
        case .z: return "Z Axis"
        }
    }

    var shortAxis: String {
        switch self {
        case .off: return ""
        case .x: return "X"
        case .y: return "Y"
        case .z: return "Z"
        }
    }
}

// Shows a 3D model: one finger turns it, two fingers move it, pinch zooms, and double-tap fits it back.
// One-finger drags turn the model, so swiping between files is off here; the ‹ › buttons move instead.
final class Model3DViewController: UIViewController {
    private static let modelColor = UIColor(red: 0.72, green: 0.76, blue: 0.82, alpha: 1)
    private static let sectionCutShader = """
        uniform float nxClipAxis;
        uniform float nxClipPos;
        #pragma body
        if (nxClipAxis > 0.5) {
            float3 wp = (scn_frame.inverseViewTransform * float4(_surface.position, 1.0)).xyz;
            float coord = nxClipAxis < 1.5 ? wp.x : (nxClipAxis < 2.5 ? wp.y : wp.z);
            if (coord > nxClipPos) { discard_fragment(); }
        }
        """
    /// Faces farther from the camera than the middle of the model are a little darker, so parts in
    /// front stand out from the parts behind them, even when they face the same way.
    private static let depthShadeShader = """
        uniform float nxShadeRadius;
        #pragma body
        if (nxShadeRadius > 0.0) {
            float middle = -(scn_frame.viewTransform * float4(0.0, 0.0, 0.0, 1.0)).z;
            float behind = clamp(((-_surface.position.z) - middle) / nxShadeRadius, -1.0, 1.0) * 0.5 + 0.5;
            float shade = 1.0 - \(depthShade) * behind;
            _surface.diffuse.rgb *= shade;
            _surface.ambient.rgb *= shade;
        }
        """
    /// How much darker the farthest faces are.
    nonisolated static let depthShade: Float = 0.28
    /// The outline: a copy of the model, a little bigger and seen from inside, drawn dark behind it.
    /// It grows with the distance to the camera, so the outline stays the same thickness on screen.
    private static let outlineGrowShader = """
        uniform float nxOutline;
        #pragma body
        float4 viewPosition = scn_node.modelViewTransform * _geometry.position;
        float depth = max(-viewPosition.z, 0.0001);
        _geometry.position.xyz += _geometry.normal * (nxOutline * depth);
        """
    /// Edge lines sit a hair toward the camera, so the faces they lie on don't hide them.
    private static let edgeLiftShader = """
        #pragma body
        float4 viewPosition = scn_node.modelViewTransform * _geometry.position;
        viewPosition.xyz *= 0.998;
        _geometry.position = scn_node.inverseModelViewTransform * viewPosition;
        """
    private static let outlineColor = UIColor(white: 0.14, alpha: 1)
    /// Edge lines are a lighter grey than the outline, so they read as fine lines.
    nonisolated static let edgeGrey: CGFloat = 0.4
    /// Edge lines and the outline are left out when a tap picks or measures a part.
    nonisolated static let outlineMask = 4

    // Let go once the model is built, so the file's data doesn't stay in memory twice.
    private(set) var inspection: CADInspector?
    private var content: Model3DContent?
    private let folder: URL?
    private let sceneView = SCNView()
    private let camera = SCNNode()
    private var home = SCNMatrix4Identity
    private var cameraDistance: Float = 3
    private var worldHalfExtent = SCNVector3(1, 1, 1)
    private var modelRoot: SCNNode?
    private var sectionAxis: SectionCutAxis = .off
    private var sectionFraction: Float = 0.5
    private let sectionBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let sectionLabel = UILabel()
    private let sectionSlider = UISlider()
    private let previousButton = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private var modelOrientation = simd_quatf(angle: 0, axis: [1, 0, 0])
    private(set) var globe: AxisGlobeView?
    // One material per color; those in the foreground color follow light and dark mode.
    private var materials: [MaterialKey: SCNMaterial] = [:]

    private struct MaterialKey: Hashable {
        let ink: DXFInk?
        let lit: Bool
    }

    // Build 68: each surface keeps its own materials; a selected part is tinted and a cut part is cut through copies
    // of them, so the cut can go through only the selected part while the rest stays whole.
    private struct LookKey: Hashable {
        let base: ObjectIdentifier
        let tint: Bool
        let cut: Bool
    }
    private var baseMaterials: [ObjectIdentifier: [SCNMaterial]] = [:]
    private var looks: [LookKey: SCNMaterial] = [:]
    private var shadeRadius: Float = 1
    /// The part the inspector has selected (its node, with everything under it), and whether only it is cut.
    private var selectedPart: SCNNode?
    private(set) var cutOnlySelected = false
    /// Filled cut faces, one node per part being cut, inside that part (so hiding the part hides its fill);
    /// rebuilt off the main thread as the cut moves.
    private var capNodes: [SCNNode] = []
    private static let capName = "nx-cap"
    private var capSources: [(node: SCNNode, owner: SCNNode, color: UIColor, points: [Float])]?
    private var capRun = 0
    private var capBusy = false
    private var capAgain = false

    init(content: Model3DContent, folder: URL?) {
        self.content = content
        self.folder = folder
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        sceneView.frame = view.bounds
        sceneView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        sceneView.backgroundColor = UIColor.systemBackground.resolvedColor(with: traitCollection)
        sceneView.allowsCameraControl = true
        // Our own lights below shade each side of the model differently, so the default headlight is off.
        sceneView.autoenablesDefaultLighting = false
        sceneView.antialiasingMode = .multisampling4X
        sceneView.accessibilityIdentifier = "model-3d"
        view.addSubview(sceneView)

        let scene = SCNScene()
        let model = SCNNode()
        self.modelRoot = model
        var zUp = true
        var low = SCNVector3(0, 0, 0)
        var high = SCNVector3(0, 0, 0)
        switch content {
        case let .mesh(mesh)?:
            inspection = CADInspector(parts: mesh.parts, root: model, scene: sceneView, host: self)
            build(mesh, into: model)
            zUp = mesh.zUp
            let extent = mesh.extent
            low = SCNVector3(Float(extent.low.x), Float(extent.low.y), Float(extent.low.z))
            high = SCNVector3(Float(extent.high.x), Float(extent.high.y), Float(extent.high.z))
        case let .scene(loaded)?:
            inspection = CADInspector(parts: [], root: model, scene: sceneView, host: self)
            let children = loaded.rootNode.childNodes
            for child in children { model.addChildNode(child) }
            // OBJ files usually have Y up already.
            zUp = false
            let box = Self.bounds(of: model)
            low = box.low
            high = box.high
        case nil:
            break
        }
        content = nil
        // The model sits around the middle; files with Z up are stood upright.
        model.position = SCNVector3(-(low.x + high.x) / 2, -(low.y + high.y) / 2, -(low.z + high.z) / 2)
        let holder = SCNNode()
        holder.addChildNode(model)
        if zUp { holder.eulerAngles = SCNVector3(-Float.pi / 2, 0, 0) }
        modelOrientation = holder.simdOrientation
        scene.rootNode.addChildNode(holder)

        addLights(to: scene)

        // The camera looks at the whole model from the front, a little from the right and above.
        let dx = max(high.x - low.x, 0.001)
        let dy = max(high.y - low.y, 0.001)
        let dz = max(high.z - low.z, 0.001)
        worldHalfExtent = zUp
            ? SCNVector3(dx / 2, dz / 2, dy / 2)
            : SCNVector3(dx / 2, dy / 2, dz / 2)
        let radius = max((dx * dx + dy * dy + dz * dz).squareRoot() / 2, 0.001)
        let lens = SCNCamera()
        lens.fieldOfView = 45
        lens.automaticallyAdjustsZRange = true
        // No screen-space shadows: they left patches of different shade on flat faces.
        // Depth shading and the outline (built with the model) separate the shapes instead.
        for (key, made) in materials where key.lit {
            made.setValue(NSNumber(value: radius), forKey: "nxShadeRadius")
        }
        shadeRadius = radius
        camera.camera = lens
        let distance = radius / sin(22.5 * Float.pi / 180) * 1.15
        cameraDistance = distance
        let length = Float(0.36 + 0.2025 + 1.0).squareRoot()
        camera.position = SCNVector3(0.6 / length * distance, 0.45 / length * distance, 1.0 / length * distance)
        camera.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camera)
        home = camera.transform

        sceneView.scene = scene
        sceneView.pointOfView = camera
        sceneView.defaultCameraController.target = SCNVector3(0, 0, 0)
        sceneView.defaultCameraController.interactionMode = .orbitTurntable
        sceneView.defaultCameraController.inertiaEnabled = true

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(fitBack))
        doubleTap.numberOfTapsRequired = 2
        sceneView.addGestureRecognizer(doubleTap)

        inspection?.onSelectCamera = { [weak self] preset in self?.applyCameraPreset(preset) }
        inspection?.onSelectSectionCut = { [weak self] axis in self?.setSectionCut(axis) }
        inspection?.onSelectCutTarget = { [weak self] only in self?.setCutOnlySelected(only) }
        inspection?.onSelectionChanged = { [weak self] node in
            self?.selectedPart = node
            self?.applySectionUniforms()
        }
        inspection?.isCutAway = { [weak self] world, node in self?.isCutAway(world, node) ?? false }
        inspection?.install(after: doubleTap)

        setupSectionBar()
        setupGlobe()

        setUpButton(previousButton, symbol: "chevron.left", action: #selector(showPrevious))
        setUpButton(nextButton, symbol: "chevron.right", action: #selector(showNext))
        previousButton.accessibilityLabel = "Previous file"
        previousButton.accessibilityIdentifier = "model-previous"
        nextButton.accessibilityLabel = "Next file"
        nextButton.accessibilityIdentifier = "model-next"
        NSLayoutConstraint.activate([
            previousButton.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            nextButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8)
        ])
        placeButtons()

        // The background and the foreground color follow light and dark mode.
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _: UITraitCollection) in
            self.applyModeColors()
        }
    }

    /// The ‹ › buttons are halfway up. With the iPhone on its side they lay on the globe and on the bar for a cut there,
    /// so from iOS 27 on they stay above both.
    private func placeButtons() {
        let middle = [previousButton, nextButton].map { $0.centerYAnchor.constraint(equalTo: view.centerYAnchor) }
        if #available(iOS 27, *), let globe {
            for one in middle { one.priority = .defaultHigh }
            NSLayoutConstraint.activate([
                previousButton.centerYAnchor.constraint(equalTo: nextButton.centerYAnchor),
                nextButton.bottomAnchor.constraint(lessThanOrEqualTo: globe.topAnchor, constant: -4),
                previousButton.bottomAnchor.constraint(lessThanOrEqualTo: sectionBar.topAnchor, constant: -4)
            ])
            registerForTraitChanges([UITraitVerticalSizeClass.self]) { (self: Self, _: UITraitCollection) in self.placeBars() }
        }
        NSLayoutConstraint.activate(middle)
    }

    private var sectionBottom: NSLayoutConstraint?, sectionTrailing: NSLayoutConstraint?
    /// With the iPhone on its side the bars for measuring and for a cut lay on the box with the model's size when the
    /// OpenSCAD bar takes room as well. There they sit right above the tools, and the long one ends beside the globe.
    private func placeBars() {
        guard let inspection, inspection.toolbar.superview != nil else { return }
        let sideways = traitCollection.verticalSizeClass == .compact
        let above = sideways ? 8 : CADInspector.aboveToolbar
        inspection.measureBottom?.constant = -above
        sectionBottom?.constant = -above
        sectionTrailing?.constant = sideways ? -(Self.globeInset + Self.globeSize + 8) : -16
    }

    private func setupSectionBar() {
        sectionBar.translatesAutoresizingMaskIntoConstraints = false
        sectionBar.layer.cornerRadius = 12
        sectionBar.clipsToBounds = true
        sectionBar.isHidden = true

        sectionLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        sectionLabel.textColor = .label
        sectionLabel.setContentHuggingPriority(.required, for: .horizontal)

        sectionSlider.minimumValue = 0
        sectionSlider.maximumValue = 1
        sectionSlider.value = 0.5
        sectionSlider.addTarget(self, action: #selector(sectionSliderChanged), for: .valueChanged)

        var offCfg = UIButton.Configuration.gray()
        offCfg.buttonSize = .mini
        offCfg.cornerStyle = .capsule
        offCfg.title = "Off"
        let offButton = UIButton(configuration: offCfg, primaryAction: UIAction { [weak self] _ in
            self?.setSectionCut(.off)
        })
        offButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = UIStackView(arrangedSubviews: [sectionLabel, sectionSlider, offButton])
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        sectionBar.contentView.addSubview(row)
        view.addSubview(sectionBar)

        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: sectionBar.contentView.topAnchor, constant: 8),
            row.bottomAnchor.constraint(equalTo: sectionBar.contentView.bottomAnchor, constant: -8),
            row.leadingAnchor.constraint(equalTo: sectionBar.contentView.leadingAnchor, constant: 12),
            row.trailingAnchor.constraint(equalTo: sectionBar.contentView.trailingAnchor, constant: -12),

            sectionBar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16)
        ])
        let trailing = sectionBar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16)
        // Above the tool bar, where the thumb already is.
        // Clear of the globe, which reaches above the tool bar.
        let bottom = sectionBar.bottomAnchor.constraint(equalTo: inspection?.toolbar.superview != nil ? inspection!.toolbar.topAnchor : view.safeAreaLayoutGuide.bottomAnchor,
                                                        constant: -CADInspector.aboveToolbar)
        NSLayoutConstraint.activate([trailing, bottom])
        sectionTrailing = trailing
        sectionBottom = bottom
    }

    /// Where the main and the soft lights shine, in the camera's own space (the camera looks along -Z).
    /// The main light comes from the upper left, the soft one from the lower right, so faces turned
    /// different ways get different brightness from every angle.
    nonisolated static let keyLightDirection = simd_normalize(SIMD3<Float>(0.45, -0.6, -1))
    nonisolated static let fillLightDirection = simd_normalize(SIMD3<Float>(-0.55, 0.35, -1))

    /// How bright a face is under our lights, from 0 to about 1, for a normal in the camera's space.
    nonisolated static func brightness(normal: SIMD3<Float>) -> Float {
        let n = simd_normalize(normal)
        let key = max(simd_dot(n, -keyLightDirection), 0) * 0.85
        let fill = max(simd_dot(n, -fillLightDirection), 0) * 0.3
        return 0.25 + key + fill
    }

    private func addLights(to scene: SCNScene) {
        let ambient = SCNNode()
        let soft = SCNLight()
        soft.type = .ambient
        soft.intensity = 250
        ambient.light = soft
        scene.rootNode.addChildNode(ambient)

        // The lights turn with the camera, so the model is never lit only from behind.
        let rig = SCNNode()
        rig.name = "light-rig"
        let constraint = SCNTransformConstraint.orientationConstraint(inWorldSpace: true) { [weak view = sceneView] node, _ in
            view?.pointOfView?.presentation.worldOrientation ?? node.worldOrientation
        }
        rig.constraints = [constraint]
        scene.rootNode.addChildNode(rig)
        for (name, direction, intensity) in [("key-light", Self.keyLightDirection, CGFloat(850)),
                                             ("fill-light", Self.fillLightDirection, CGFloat(300))] {
            let node = SCNNode()
            node.name = name
            let light = SCNLight()
            light.type = .directional
            light.intensity = intensity
            node.light = light
            node.simdLook(at: direction, up: [0, 1, 0], localFront: [0, 0, -1])
            rig.addChildNode(node)
        }
    }

    /// The globe's width and height, in points.
    nonisolated static let globeSize: CGFloat = 108
    /// Room between the globe and the screen's right edge.
    nonisolated static let globeInset: CGFloat = 12

    // The X/Y/Z globe at the bottom right, beside the tool bar.
    private func setupGlobe() {
        let globe = AxisGlobeView(modelOrientation: modelOrientation)
        globe.follow = sceneView
        globe.onPick = { [weak self] direction in self?.look(fromWorldDirection: direction) }
        globe.onDrag = { [weak self] yaw, pitch in self?.orbit(yaw: yaw, pitch: pitch) }
        globe.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(globe)
        // Its bottom lines up with the tool bar's bottom, inside the safe area, so nothing is cut off.
        let bottom: NSLayoutConstraint
        if let toolbar = inspection?.toolbar, toolbar.superview != nil {
            bottom = globe.bottomAnchor.constraint(equalTo: toolbar.bottomAnchor)
        } else {
            bottom = globe.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -12)
        }
        NSLayoutConstraint.activate([
            globe.widthAnchor.constraint(equalToConstant: Self.globeSize),
            globe.heightAnchor.constraint(equalToConstant: Self.globeSize),
            globe.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -Self.globeInset),
            bottom
        ])
        // The tool bar moves left so it never runs under the globe.
        if let toolbar = inspection?.toolbar, toolbar.superview != nil {
            toolbar.trailingAnchor.constraint(lessThanOrEqualTo: globe.leadingAnchor, constant: -8).isActive = true
        }
        self.globe = globe
    }

    /// Turns the camera, smoothly, to look at the model from a direction in scene space.
    func look(fromWorldDirection direction: SIMD3<Float>) {
        sceneView.defaultCameraController.stopInertia()
        let viewpoint = sceneView.pointOfView ?? camera
        let place = AxisGlobeView.placement(direction: direction, distance: cameraDistance)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = Self.cameraGlide
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        viewpoint.simdPosition = place.position
        viewpoint.simdLook(at: .zero, up: place.up, localFront: [0, 0, -1])
        SCNTransaction.commit()
        sceneView.defaultCameraController.target = SCNVector3(0, 0, 0)
    }

    /// Turns the camera around the point it looks at, as dragging the globe does.
    func orbit(yaw: Float, pitch: Float) {
        let controller = sceneView.defaultCameraController
        controller.stopInertia()
        let viewpoint = sceneView.pointOfView ?? camera
        let target = SIMD3<Float>(controller.target)
        // Free turning in every direction, with no stop over the top or bottom.
        let place = AxisGlobeView.trackball(position: viewpoint.simdPosition, orientation: viewpoint.simdOrientation,
                                            target: target, yaw: yaw, pitch: pitch)
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0
        viewpoint.simdPosition = place.position
        viewpoint.simdOrientation = place.orientation
        SCNTransaction.commit()
    }

    /// How long the camera takes to glide to a new view; instant with Reduce Motion.
    static var cameraGlide: CFTimeInterval { Motion.glide(0.55) }

    private func setUpButton(_ button: UIButton, symbol: String, action: Selector) {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .capsule
        configuration.image = UIImage(systemName: symbol)
        button.configuration = configuration
        button.translatesAutoresizingMaskIntoConstraints = false
        button.addTarget(self, action: action, for: .touchUpInside)
        button.isHidden = true
        view.addSubview(button)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        if #available(iOS 27, *) { placeBars() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard let page else { return }
        page.lockPaging(true)
        previousButton.isHidden = page.index <= 0
        nextButton.isHidden = page.index >= page.count - 1
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        page?.lockPaging(false)
    }

    // The viewer page this view is on, for the ‹ › buttons.
    private var page: PageController? {
        var node: UIViewController? = parent
        while let current = node {
            if let found = current as? PageController { return found }
            node = current.parent
        }
        return nil
    }

    @objc private func showPrevious() { page?.step?(-1) }
    @objc private func showNext() { page?.step?(1) }

    func applyCameraPreset(_ preset: Model3DCameraPreset) {
        sceneView.defaultCameraController.stopInertia()
        let viewpoint = sceneView.pointOfView ?? camera
        let d = cameraDistance
        SCNTransaction.begin()
        SCNTransaction.animationDuration = Self.cameraGlide
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
        viewpoint.camera?.fieldOfView = 45
        switch preset {
        case .iso:
            viewpoint.transform = home
        case .top:
            viewpoint.position = SCNVector3(0, d, d * 0.001)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        case .bottom:
            viewpoint.position = SCNVector3(0, -d, d * 0.001)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        case .front:
            viewpoint.position = SCNVector3(0, 0, d)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        case .back:
            viewpoint.position = SCNVector3(0, 0, -d)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        case .right:
            viewpoint.position = SCNVector3(d, 0, 0)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        case .left:
            viewpoint.position = SCNVector3(-d, 0, 0)
            viewpoint.look(at: SCNVector3(0, 0, 0))
        }
        SCNTransaction.commit()
        sceneView.defaultCameraController.target = SCNVector3(0, 0, 0)
    }

    func setSectionCut(_ axis: SectionCutAxis, fraction: Float? = nil) {
        let changingAxis = axis != sectionAxis
        sectionAxis = axis
        if let fraction {
            sectionFraction = min(max(fraction, 0), 1)
            sectionSlider.value = sectionFraction
        } else if changingAxis && axis != .off {
            sectionFraction = 0.5
            sectionSlider.value = 0.5
        }
        inspection?.activeSectionAxis = axis
        inspection?.refresh()
        let showing = axis != .off
        if showing && sectionBar.isHidden {
            sectionBar.alpha = 0
            sectionBar.transform = CGAffineTransform(translationX: 0, y: 14)
            sectionBar.isHidden = false
        }
        UIView.animate(withDuration: Motion.glide(0.34), delay: 0, usingSpringWithDamping: Motion.current == .standard ? 0.84 : 1, initialSpringVelocity: 0,
                       options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.sectionBar.alpha = showing ? 1 : 0
            self.sectionBar.transform = showing ? .identity : CGAffineTransform(translationX: 0, y: 14)
        } completion: { _ in
            if self.sectionAxis == .off { self.sectionBar.isHidden = true }
        }
        applySectionUniforms()
    }

    @objc private func sectionSliderChanged() {
        sectionFraction = sectionSlider.value
        applySectionUniforms()
    }

    func setCutOnlySelected(_ only: Bool) {
        cutOnlySelected = only
        inspection?.activeCutOnlySelected = only
        inspection?.refresh()
        applySectionUniforms()
    }

    /// Where the cut is, along its world axis (the model sits around the middle).
    private var clipPosition: Float {
        let half: Float
        switch sectionAxis {
        case .off: half = 1
        case .x: half = max(worldHalfExtent.x, 0.001)
        case .y: half = max(worldHalfExtent.y, 0.001)
        case .z: half = max(worldHalfExtent.z, 0.001)
        }
        let span = half * 1.04
        return -span + sectionFraction * (2 * span)
    }

    private func isUnder(_ node: SCNNode, _ top: SCNNode?) -> Bool {
        guard let top else { return false }
        var current: SCNNode? = node
        while let n = current {
            if n === top { return true }
            current = n.parent
        }
        return false
    }

    /// Whether the cut goes through this node: every part, or only the selected one.
    private func isCut(_ node: SCNNode) -> Bool {
        guard sectionAxis != .off, node.name != Self.capName else { return false }
        return !cutOnlySelected || isUnder(node, selectedPart)
    }

    /// Build 68: a spot on a part past the cut is cut away, so a tap there measures what is behind it.
    func isCutAway(_ world: SIMD3<Float>, _ node: SCNNode) -> Bool {
        guard sectionAxis != .off, isCut(node) else { return false }
        return world[sectionAxis.rawValue - 1] > clipPosition
    }

    private func look(_ base: SCNMaterial, tint: Bool, cut: Bool) -> SCNMaterial {
        guard tint || cut else { return base }
        let key = LookKey(base: ObjectIdentifier(base), tint: tint, cut: cut)
        if let known = looks[key] { return known }
        guard let made = base.copy() as? SCNMaterial else { return base }
        if tint { made.emission.contents = UIColor.systemYellow.withAlphaComponent(0.4) }
        if cut {
            var modifiers = made.shaderModifiers ?? [:]
            modifiers[.fragment] = Self.sectionCutShader
            made.shaderModifiers = modifiers
        }
        if made.shaderModifiers?[.surface] != nil { made.setValue(NSNumber(value: shadeRadius), forKey: "nxShadeRadius") }
        if base === hullMaterial { made.setValue(NSNumber(value: ModelOutline.outlineWidth), forKey: "nxOutline") }
        looks[key] = made
        return made
    }

    /// Puts each surface's materials as they should look now (tinted when selected, cut when the cut goes through
    /// it), then fills the cut faces.
    private func applySectionUniforms() {
        guard let root = modelRoot else { return }
        let clipPos = clipPosition
        if sectionAxis != .off {
            let at = String(format: "Cut %@ %.1f mm", sectionAxis.shortAxis, clipPos)
            if cutOnlySelected {
                sectionLabel.text = selectedPart == nil ? "Select a part to cut it" : at + " · " + (inspection?.selectedName ?? "")
            } else {
                sectionLabel.text = at
            }
        }
        root.enumerateHierarchy { node, _ in
            guard let geometry = node.geometry, node.name != Self.capName else { return }
            let id = ObjectIdentifier(geometry)
            let bases = baseMaterials[id] ?? geometry.materials
            baseMaterials[id] = bases
            let tint = node.categoryBitMask != Self.outlineMask && isUnder(node, selectedPart)
            let cut = isCut(node)
            let wanted = bases.map { look($0, tint: tint, cut: cut) }
            if wanted.count != geometry.materials.count || zip(wanted, geometry.materials).contains(where: { $0 !== $1 }) {
                geometry.materials = wanted
            }
        }
        for (key, made) in looks where key.cut {
            made.setValue(NSNumber(value: Float(sectionAxis.rawValue)), forKey: "nxClipAxis")
            made.setValue(NSNumber(value: clipPos), forKey: "nxClipPos")
        }
        updateCaps()
    }

    // MARK: Filled cut faces

    /// The surfaces that can be cut, in world space, read once.
    private func readCapSources() -> [(node: SCNNode, owner: SCNNode, color: UIColor, points: [Float])] {
        if let known = capSources { return known }
        guard let root = modelRoot else { return [] }
        var found: [(node: SCNNode, owner: SCNNode, color: UIColor, points: [Float])] = []
        var total = 0
        root.enumerateHierarchy { node, _ in
            guard node.categoryBitMask & 1 != 0, node.categoryBitMask != Self.outlineMask, node.name != Self.capName,
                  let geometry = node.geometry, geometry.elements.first?.primitiveType == .triangles,
                  let raw = MeshMeasure.raw(of: node, in: node) else { return }
            let m = node.simdWorldTransform
            var points: [Float] = []
            points.reserveCapacity(raw.triangles.count * 9)
            for t in raw.triangles {
                for i in [t.x, t.y, t.z] {
                    guard raw.positions.indices.contains(Int(i)) else { continue }
                    let q = m * SIMD4<Float>(raw.positions[Int(i)], 1)
                    points.append(q.x); points.append(q.y); points.append(q.z)
                }
            }
            total += points.count / 9
            let color = ((bases(of: geometry).first?.diffuse.contents) as? UIColor) ?? Self.modelColor
            found.append((node, node.parent ?? root, color, points))
        }
        // Very big models leave the cut faces open, as before: working them out while dragging would be slow.
        capSources = total <= Self.maxCapTriangles ? found : []
        return capSources ?? []
    }
    nonisolated static let maxCapTriangles = 1_500_000

    private func bases(of geometry: SCNGeometry) -> [SCNMaterial] { baseMaterials[ObjectIdentifier(geometry)] ?? geometry.materials }

    private func updateCaps() {
        guard sectionAxis != .off else { removeCaps(); return }
        if capBusy { capAgain = true; return }
        let axis = sectionAxis.rawValue - 1, at = clipPosition
        // One fill per part: its surfaces together, so a hole through the part stays open.
        var groups: [ObjectIdentifier: (owner: SCNNode, color: UIColor, lists: [[Float]])] = [:]
        var order: [ObjectIdentifier] = []
        for source in readCapSources() where isCut(source.node) && !isHiddenUp(source.node) {
            let key = ObjectIdentifier(source.owner)
            if groups[key] == nil { groups[key] = (source.owner, source.color, []); order.append(key) }
            groups[key]?.lists.append(source.points)
        }
        let work = order.compactMap { groups[$0] }
        let lists = work.map { $0.lists }
        let eps = max(max(worldHalfExtent.x, worldHalfExtent.y, worldHalfExtent.z) * 2e-6, 1e-6)
        capRun += 1
        let run = capRun
        capBusy = true
        Task { [weak self] in
            let loops: [[[SIMD2<Float>]]] = await Task.detached(priority: .userInitiated) {
                lists.map { Self.sectionLoops($0, axis: axis, at: at, eps: eps) }
            }.value
            guard let self else { return }
            self.capBusy = false
            if self.capAgain { self.capAgain = false; self.updateCaps(); return }
            guard run == self.capRun, self.sectionAxis != .off else { return }
            self.showCaps(zip(work, loops).map { (owner: $0.0.owner, color: $0.0.color, loops: $0.1) }, axis: axis, at: at)
        }
    }

    private func isHiddenUp(_ node: SCNNode) -> Bool {
        var current: SCNNode? = node
        while let n = current {
            if n.isHidden { return true }
            if n === modelRoot { break }
            current = n.parent
        }
        return false
    }

    private func removeCaps() {
        inspection?.forget(capNodes)
        capNodes.forEach { $0.removeFromParentNode() }
        capNodes.removeAll()
    }

    private func showCaps(_ fills: [(owner: SCNNode, color: UIColor, loops: [[SIMD2<Float>]])], axis: Int, at: Float) {
        removeCaps()
        let u = (axis + 1) % 3, v = (axis + 2) % 3
        var basis = matrix_identity_float4x4
        var cu = SIMD4<Float>(0, 0, 0, 0), cv = SIMD4<Float>(0, 0, 0, 0), ca = SIMD4<Float>(0, 0, 0, 0), origin = SIMD4<Float>(0, 0, 0, 1)
        cu[u] = 1; cv[v] = 1; ca[axis] = 1; origin[axis] = at
        basis.columns = (cu, cv, ca, origin)
        for fill in fills where !fill.loops.isEmpty {
            let path = UIBezierPath()
            path.usesEvenOddFillRule = true
            for loop in fill.loops {
                guard let first = loop.first else { continue }
                path.move(to: CGPoint(x: CGFloat(first.x), y: CGFloat(first.y)))
                for p in loop.dropFirst() { path.addLine(to: CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))) }
                path.close()
            }
            let shape = SCNShape(path: path, extrusionDepth: 0)
            let made = SCNMaterial()
            var r: CGFloat = 0.6, g: CGFloat = 0.65, b: CGFloat = 0.72, a: CGFloat = 1
            fill.color.getRed(&r, green: &g, blue: &b, alpha: &a)
            made.diffuse.contents = UIColor(red: r * 0.86, green: g * 0.86, blue: b * 0.86, alpha: 1)
            made.lightingModel = .blinn
            made.locksAmbientWithDiffuse = true
            made.isDoubleSided = true
            if isUnder(fill.owner, selectedPart) { made.emission.contents = UIColor.systemYellow.withAlphaComponent(0.4) }
            shape.materials = [made]
            let node = SCNNode(geometry: shape)
            node.name = Self.capName
            node.categoryBitMask = 1
            node.castsShadow = false
            fill.owner.addChildNode(node)
            node.simdWorldTransform = basis
            capNodes.append(node)
        }
    }

    /// Where a cut along one world axis crosses triangles (9 floats each), joined end to end into closed loops on
    /// the cut, in the cut's own 2D coordinates. Ends that don't meet (a surface with gaps) are left out.
    nonisolated static func sectionLoops(_ lists: [[Float]], axis a: Int, at w: Float, eps: Float) -> [[SIMD2<Float>]] {
        let u = (a + 1) % 3, v = (a + 2) % 3
        struct Key: Hashable { let x: Int64; let y: Int64 }
        func key(_ p: SIMD2<Float>) -> Key { Key(x: Int64((p.x / eps).rounded()), y: Int64((p.y / eps).rounded())) }
        var segments: [(SIMD2<Float>, SIMD2<Float>)] = []
        for list in lists {
            var i = 0
            while i + 8 < list.count {
                var cross: [SIMD2<Float>] = []
                for k in 0..<3 {
                    let p = i + k * 3, q = i + ((k + 1) % 3) * 3
                    let dp = list[p + a] - w, dq = list[q + a] - w
                    if (dp < 0) != (dq < 0) {
                        let f = dp / (dp - dq)
                        cross.append(SIMD2(list[p + u] + (list[q + u] - list[p + u]) * f, list[p + v] + (list[q + v] - list[p + v]) * f))
                    }
                }
                if cross.count == 2, key(cross[0]) != key(cross[1]) { segments.append((cross[0], cross[1])) }
                i += 9
            }
        }
        var ends: [Key: [Int]] = [:]
        for (i, s) in segments.enumerated() { ends[key(s.0), default: []].append(i); ends[key(s.1), default: []].append(i) }
        var used = [Bool](repeating: false, count: segments.count)
        var loops: [[SIMD2<Float>]] = []
        for i in segments.indices where !used[i] {
            used[i] = true
            var points = [segments[i].0, segments[i].1]
            let start = key(points[0])
            while true {
                let last = key(points[points.count - 1])
                if last == start { break }
                guard let next = ends[last]?.first(where: { !used[$0] }) else { break }
                used[next] = true
                let s = segments[next]
                points.append(key(s.0) == last ? s.1 : s.0)
            }
            if points.count >= 4, key(points[points.count - 1]) == start { points.removeLast(); loops.append(points) }
        }
        return loops
    }

    @objc private func fitBack() {
        applyCameraPreset(.iso)
    }

    private func applyModeColors() {
        sceneView.backgroundColor = UIColor.systemBackground.resolvedColor(with: traitCollection)
        let foreground = UIColor.label.resolvedColor(with: traitCollection)
        for (key, material) in materials where key.ink == DXFInk.foreground { material.diffuse.contents = foreground }
        if !looks.isEmpty { looks.removeAll(); applySectionUniforms() }
    }

    // MARK: Building the model

    private func material(_ ink: DXFInk?, lit: Bool) -> SCNMaterial {
        let key = MaterialKey(ink: ink, lit: lit)
        if let known = materials[key] { return known }
        let color: UIColor
        switch ink {
        case nil:
            color = Self.modelColor
        case .foreground?:
            color = UIColor.label.resolvedColor(with: traitCollection)
        case let .rgb(r, g, b)?:
            color = UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        }
        let made = SCNMaterial()
        made.diffuse.contents = color
        made.lightingModel = lit ? .blinn : .constant
        // The soft fill light uses the model's own color, so shaded sides keep it.
        made.locksAmbientWithDiffuse = true
        made.isDoubleSided = true
        if lit { made.shaderModifiers = [.surface: Self.depthShadeShader] }
        materials[key] = made
        return made
    }

    private lazy var hullMaterial: SCNMaterial = {
        let made = SCNMaterial()
        // Lit, so the outline's normals reach the shader; black, so only the emission shows.
        made.lightingModel = .lambert
        made.diffuse.contents = UIColor.black
        made.ambient.contents = UIColor.black
        made.emission.contents = Model3DViewController.outlineColor
        made.isDoubleSided = false
        made.cullMode = .front
        made.shaderModifiers = [.geometry: Model3DViewController.outlineGrowShader]
        made.setValue(NSNumber(value: ModelOutline.outlineWidth), forKey: "nxOutline")
        return made
    }()

    private lazy var edgeMaterial: SCNMaterial = {
        let made = SCNMaterial()
        made.lightingModel = .constant
        made.diffuse.contents = UIColor(white: Model3DViewController.edgeGrey, alpha: 1)
        made.isDoubleSided = true
        made.shaderModifiers = [.geometry: Model3DViewController.edgeLiftShader]
        return made
    }()

    private func build(_ mesh: Model3D, into node: SCNNode) {
        // Each part's surfaces together make one shape for its edge lines and outline.
        var shapes: [(node: SCNNode, lists: [MeshPositions])] = []
        var shapeIndex: [ObjectIdentifier: Int] = [:]
        for surface in mesh.surfaces where surface.positions.count >= 9 {
            let target = inspection?.node(for: surface.part) ?? node
            target.addChildNode(Self.surfaceNode(surface.positions, material(surface.ink, lit: true)))
            if let at = shapeIndex[ObjectIdentifier(target)] {
                shapes[at].lists.append(surface.positions)
            } else {
                shapeIndex[ObjectIdentifier(target)] = shapes.count
                shapes.append((target, [surface.positions]))
            }
        }
        addOutlines(shapes)
        for group in mesh.lines where group.positions.count >= 6 {
            (inspection?.node(for: group.part) ?? node).addChildNode(Self.lineNode(group.positions, material(group.ink, lit: false), primitive: .line))
        }
        for group in mesh.points where group.positions.count >= 3 {
            node.addChildNode(Self.lineNode(group.positions, material(group.ink, lit: false), primitive: .point))
        }
        // Fills and text are flat shapes, one each; a limit keeps big drawings smooth to turn.
        for fill in mesh.flats.prefix(2000) {
            if let flat = Self.flatNode(fill, offset: mesh.offset, material(fill.ink, lit: false)) { node.addChildNode(flat) }
        }
        for label in mesh.labels.prefix(1000) {
            if let text = Self.textNode(label, offset: mesh.offset, material(label.ink, lit: false)) { node.addChildNode(text) }
        }
        for picture in mesh.pictures {
            node.addChildNode(pictureNode(picture, offset: mesh.offset))
        }
    }

    /// Works out the edge lines and outline away from the main thread, then adds them to each part.
    private func addOutlines(_ shapes: [(node: SCNNode, lists: [MeshPositions])]) {
        var total = 0
        for shape in shapes {
            for list in shape.lists { total += list.count / 9 }
        }
        guard total > 0, total <= ModelOutline.maxTriangles else { return }
        let nodes: [SCNNode] = shapes.map { $0.node }
        let lists: [[MeshPositions]] = shapes.map { $0.lists }
        Task { [weak self] in
            let results: [ModelOutline.Result?] = await Task.detached(priority: .userInitiated) {
                lists.map { ModelOutline.make($0) }
            }.value
            guard let self else { return }
            for (target, result) in zip(nodes, results) {
                if let result { self.attachOutline(result, to: target) }
            }
            // A cut already on reaches the new lines too.
            self.applySectionUniforms()
        }
    }

    private func attachOutline(_ result: ModelOutline.Result, to parent: SCNNode) {
        let stride = MemoryLayout<SIMD3<Float>>.stride
        let pointData = result.points.withUnsafeBufferPointer { Data(buffer: $0) }
        let normalData = result.normals.withUnsafeBufferPointer { Data(buffer: $0) }
        let points = SCNGeometrySource(data: pointData, semantic: .vertex, vectorCount: result.points.count,
                                       usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                       dataOffset: 0, dataStride: stride)
        let normals = SCNGeometrySource(data: normalData, semantic: .normal, vectorCount: result.normals.count,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                        dataOffset: 0, dataStride: stride)
        if result.triangles.count >= 3 {
            let indices = result.triangles.withUnsafeBufferPointer { Data(buffer: $0) }
            let element = SCNGeometryElement(data: indices, primitiveType: .triangles,
                                             primitiveCount: result.triangles.count / 3, bytesPerIndex: 4)
            let geometry = SCNGeometry(sources: [points, normals], elements: [element])
            geometry.materials = [hullMaterial]
            let hull = SCNNode(geometry: geometry)
            hull.name = "outline-hull"
            hull.categoryBitMask = Self.outlineMask
            hull.castsShadow = false
            parent.addChildNode(hull)
        }
        if result.edges.count >= 2 {
            let indices = result.edges.withUnsafeBufferPointer { Data(buffer: $0) }
            let element = SCNGeometryElement(data: indices, primitiveType: .line,
                                             primitiveCount: result.edges.count / 2, bytesPerIndex: 4)
            let geometry = SCNGeometry(sources: [points], elements: [element])
            geometry.materials = [edgeMaterial]
            let lines = SCNNode(geometry: geometry)
            lines.name = "outline-edges"
            lines.categoryBitMask = Self.outlineMask
            lines.castsShadow = false
            parent.addChildNode(lines)
        }
    }

    // Sequential vertices need no explicit index buffer; SceneKit reads 0, 1, 2… directly.
    private static func element(_ vertexCount: Int, _ primitive: SCNGeometryPrimitiveType, primitives: Int) -> SCNGeometryElement {
        SCNGeometryElement(data: nil, primitiveType: primitive, primitiveCount: primitives, bytesPerIndex: 0)
    }

    private static func source(_ data: Data, _ semantic: SCNGeometrySource.Semantic, count: Int) -> SCNGeometrySource {
        SCNGeometrySource(data: data, semantic: semantic, vectorCount: count, usesFloatComponents: true,
                          componentsPerVector: 3, bytesPerComponent: 4, dataOffset: 0, dataStride: 12)
    }

    // Triangles with one normal per face, so edges stay crisp.
    static func surfaceNode(_ coordinates: MeshPositions, _ material: SCNMaterial) -> SCNNode {
        let vertexCount = (coordinates.count / 9) * 3
        var normals = Data(count: vertexCount * 12)
        coordinates.withFloats { positions in
            normals.withUnsafeMutableBytes { raw in
                let n = raw.bindMemory(to: Float.self)
                var t = 0
                while t < vertexCount * 3 {
                    let ax = positions[t], ay = positions[t + 1], az = positions[t + 2]
                    let ux = positions[t + 3] - ax, uy = positions[t + 4] - ay, uz = positions[t + 5] - az
                    let vx = positions[t + 6] - ax, vy = positions[t + 7] - ay, vz = positions[t + 8] - az
                    var nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx
                    let size = (nx * nx + ny * ny + nz * nz).squareRoot()
                    if size > 0 {
                        nx /= size
                        ny /= size
                        nz /= size
                    } else {
                        nx = 0
                        ny = 0
                        nz = 1
                    }
                    for k in 0..<3 {
                        n[t + k * 3] = nx
                        n[t + k * 3 + 1] = ny
                        n[t + k * 3 + 2] = nz
                    }
                    t += 9
                }
            }
        }
        let vertices = source(coordinates.vertexData, .vertex, count: vertexCount)
        let geometry = SCNGeometry(sources: [vertices, source(normals, .normal, count: vertexCount)],
                                   elements: [element(vertexCount, .triangles, primitives: vertexCount / 3)])
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    // Lines are two ends per segment; points one each.
    private static func lineNode(_ positions: MeshPositions, _ material: SCNMaterial, primitive: SCNGeometryPrimitiveType) -> SCNNode {
        let perPrimitive = primitive == .line ? 2 : 1
        let vertexCount = (positions.count / (3 * perPrimitive)) * perPrimitive
        let shape = element(vertexCount, primitive, primitives: vertexCount / perPrimitive)
        if primitive == .point {
            shape.pointSize = 4
            shape.minimumPointScreenSpaceRadius = 2
            shape.maximumPointScreenSpaceRadius = 4
        }
        let vertices = source(positions.vertexData, .vertex, count: vertexCount)
        let geometry = SCNGeometry(sources: [vertices], elements: [shape])
        geometry.materials = [material]
        return SCNNode(geometry: geometry)
    }

    // The axes and shift of a flat thing in the model.
    private static func placement(_ x: DXFVec, _ y: DXFVec, _ z: DXFVec, _ origin: DXFVec) -> SCNMatrix4 {
        SCNMatrix4(m11: Float(x.x), m12: Float(x.y), m13: Float(x.z), m14: 0,
                   m21: Float(y.x), m22: Float(y.y), m23: Float(y.z), m24: 0,
                   m31: Float(z.x), m32: Float(z.y), m33: Float(z.z), m34: 0,
                   m41: Float(origin.x), m42: Float(origin.y), m43: Float(origin.z), m44: 1)
    }

    // A fill (hatch or solid) as a flat shape in its own plane; holes stay open.
    private static func flatNode(_ fill: DXFFill, offset: DXFVec, _ material: SCNMaterial) -> SCNNode? {
        guard let first = fill.rings.first(where: { $0.count >= 3 }) else { return nil }
        // The plane's direction from the outline (Newell's method).
        var normal = DXFVec()
        for i in 0..<first.count {
            let a = first[i], b = first[(i + 1) % first.count]
            normal.x += (a.y - b.y) * (a.z + b.z)
            normal.y += (a.z - b.z) * (a.x + b.x)
            normal.z += (a.x - b.x) * (a.y + b.y)
        }
        let plane = DXFMatrix.ocs(normal.length > 0 ? normal : DXFVec(0, 0, 1))
        let origin = first[0] - offset
        let path = UIBezierPath()
        path.usesEvenOddFillRule = true
        for ring in fill.rings where ring.count >= 3 {
            for (index, point) in ring.enumerated() {
                let relative = point - offset - origin
                let flat = CGPoint(x: relative.dot(plane.ax), y: relative.dot(plane.ay))
                if index == 0 { path.move(to: flat) } else { path.addLine(to: flat) }
            }
            path.close()
        }
        let shape = SCNShape(path: path, extrusionDepth: 0)
        shape.materials = [material]
        let node = SCNNode(geometry: shape)
        node.transform = placement(plane.ax, plane.ay, plane.az, origin)
        return node
    }

    // Text as flat letter outlines, standing where the drawing puts it.
    private static func textNode(_ label: DXFLabel, offset: DXFVec, _ material: SCNMaterial) -> SCNNode? {
        guard let shape = DXFTextShape.local(label) else { return nil }
        // Some letters of iOS's font (a, e, 2) have outlines that cross themselves. SceneKit left those letters out.
        var outline = shape.path
        if #available(iOS 27, *) { outline = outline.normalized() }
        let geometry = SCNShape(path: UIBezierPath(cgPath: outline), extrusionDepth: 0)
        geometry.materials = [material]
        let node = SCNNode(geometry: geometry)
        let x = label.xAxis * Double(shape.sx), y = label.yAxis * Double(shape.sy)
        let z = label.xAxis.cross(label.yAxis).unit
        node.transform = placement(x, y, z.length > 0 ? z : DXFVec(0, 0, 1), label.origin - offset)
        return node
    }

    // A picture on its rectangle, or a frame when its file isn't next to the drawing.
    private func pictureNode(_ picture: DXFPicture, offset: DXFVec) -> SCNNode {
        let a = picture.corner - offset
        let b = a + picture.u
        let c = b + picture.v
        let d = a + picture.v
        if let folder, !picture.file.isEmpty,
           let image = UIImage(contentsOfFile: folder.appendingPathComponent(picture.file).path) {
            let corners = [a, b, c, d].map { SCNVector3(Float($0.x), Float($0.y), Float($0.z)) }
            // The picture's top edge is its upper side.
            let mapping = SCNGeometrySource(textureCoordinates: [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1),
                                                                 CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 0)])
            let face = SCNGeometryElement(indices: [UInt32(0), 1, 2, 0, 2, 3], primitiveType: .triangles)
            let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: corners), mapping], elements: [face])
            let surface = SCNMaterial()
            surface.diffuse.contents = image
            surface.lightingModel = .constant
            surface.isDoubleSided = true
            geometry.materials = [surface]
            return SCNNode(geometry: geometry)
        }
        var frame: [Float] = []
        for (from, to) in [(a, b), (b, c), (c, d), (d, a)] {
            frame += [Float(from.x), Float(from.y), Float(from.z), Float(to.x), Float(to.y), Float(to.z)]
        }
        return Self.lineNode(.array(frame), material(picture.ink, lit: false), primitive: .line)
    }

    // The box around everything with a shape, in the model's own coordinates.
    private static func bounds(of root: SCNNode) -> (low: SCNVector3, high: SCNVector3) {
        var low = SCNVector3(Float.infinity, Float.infinity, Float.infinity)
        var high = SCNVector3(-Float.infinity, -Float.infinity, -Float.infinity)
        root.enumerateHierarchy { node, _ in
            guard node.geometry != nil else { return }
            let box = node.boundingBox
            for x in [box.min.x, box.max.x] {
                for y in [box.min.y, box.max.y] {
                    for z in [box.min.z, box.max.z] {
                        let p = node.convertPosition(SCNVector3(x, y, z), to: root)
                        guard p.x.isFinite, p.y.isFinite, p.z.isFinite else { continue }
                        low = SCNVector3(min(low.x, p.x), min(low.y, p.y), min(low.z, p.z))
                        high = SCNVector3(max(high.x, p.x), max(high.y, p.y), max(high.z, p.z))
                    }
                }
            }
        }
        if low.x > high.x { return (low: SCNVector3(0, 0, 0), high: SCNVector3(0, 0, 0)) }
        return (low: low, high: high)
    }
}
