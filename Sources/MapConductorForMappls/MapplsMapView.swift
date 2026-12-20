import Combine
import Foundation
@_spi(MapConductorDriver) import MapConductorCore
import MapplsMap
import SwiftUI
import UIKit

public struct MapplsMapView: View {
    @ObservedObject private var state: MapplsViewState

    private let handlers: MapViewHandlers<MapplsViewState>
    private let cameraRestriction: CameraRestriction?
    private let style: MapViewStyle?
    private let onStyleDiagnostics: (([String]) -> Void)?
    private let content: () -> MapViewContent

    public init(
        state: MapplsViewState,
        cameraRestriction: CameraRestriction? = nil,
        onMapLoaded: OnMapLoadedHandler<MapplsViewState>? = nil,
        onMapClick: OnMapEventHandler? = nil,
        onMapLongClick: OnMapEventHandler? = nil,
        onCameraMoveStart: OnCameraMoveHandler? = nil,
        onCameraMove: OnCameraMoveHandler? = nil,
        onCameraMoveEnd: OnCameraMoveHandler? = nil,
        sdkInitialize: (() -> Void)? = nil,
        /// How the map looks, when the app states it rather than naming a
        /// design. `MapConductorVectorStyle` builds one; what happens
        /// underneath depends on this backend and the app does not have to
        /// know.
        style: MapViewStyle? = nil,
        onStyleDiagnostics: (([String]) -> Void)? = nil,
        @MapViewContentBuilder content: @escaping () -> MapViewContent = { MapViewContent() }
    ) {
        self.state = state
        self.handlers = MapViewHandlers(
            onMapLoaded: onMapLoaded,
            onMapClick: onMapClick,
            onMapLongClick: onMapLongClick,
            onCameraMoveStart: onCameraMoveStart,
            onCameraMove: onCameraMove,
            onCameraMoveEnd: onCameraMoveEnd,
            sdkInitialize: sdkInitialize
        )
        self.cameraRestriction = cameraRestriction
        self.style = style
        self.onStyleDiagnostics = onStyleDiagnostics
        self.content = content
    }

    public var body: some View {
        // The provider's registry is in scope only while content is being assembled —
        // the same window in which Compose provides `LocalMapServiceRegistry` around the
        // content lambda. Bracketing the pass lets a removed plugin be noticed.
        let support = state.serviceRegistry.get(MarkerRenderingSupportKey.self)
        support?.beginContentPass()
        let mapContent = MapServiceRegistryScope.with(state.serviceRegistry) { content() }
        support?.endContentPass()
        return MapViewBase(
            attributionRules: state.mapDesignType.attributionRules,
            camera: state.cameraPosition,
            content: mapContent
        ) {
            MapplsMapViewRepresentable(
                state: state,
                cameraRestriction: cameraRestriction,
                handlers: handlers,
                style: style,
                onStyleDiagnostics: onStyleDiagnostics,
                content: mapContent
            )
        }
    }
}

private struct MapplsMapViewRepresentable: UIViewRepresentable {
    @ObservedObject var state: MapplsViewState
    let cameraRestriction: CameraRestriction?

    let handlers: MapViewHandlers<MapplsViewState>
    let style: MapViewStyle?
    let onStyleDiagnostics: (([String]) -> Void)?
    let content: MapViewContent

    func makeCoordinator() -> Coordinator {
        Coordinator(state: state, handlers: handlers)
    }

    func makeUIView(context: Context) -> MapHostView<MGLMapView> {
        // 認証コンフィグ（*.i.conf / *.i.olf）の読み込み。地図生成前に必ず入れる。
        MapplsInitSDK.ensureInitialized()
        if let sdkInitialize = handlers.sdkInitialize {
            Coordinator.runOnce(sdkInitialize)
        }

        // SDK の MapplsMapView（MGLMapView のサブクラス）を使う。認証と
        // アカウント既定スタイルの読み込みはこのクラスが内部で行う。
        // 名前がこの SwiftUI ビューと衝突するのでモジュール修飾で参照する。
        let mapView = MapplsMap.MapplsMapView(frame: .zero)
        // Install the delegate before the style loads. Cached styles can
        // finish loading quickly, and missing that callback leaves overlays waiting.
        mapView.delegate = context.coordinator
        // Prefer full-resolution rendering on Retina displays.
        // (Mappls uses the view's pixel ratio for both tiles and symbols.)
        mapView.contentScaleFactor = UIScreen.main.scale
        mapView.layer.contentsScale = UIScreen.main.scale
        // スタイルは URL ではなくアカウント紐付きのスタイル名（MapplsDesign 参照）。
        // 空文字＝アカウント既定スタイルで、その場合は SDK に任せる。
        let designName = state.mapDesignType.styleName
        if !designName.isEmpty {
            mapView.setMapplsMapStyle(designName)
        }
        context.coordinator.appliedStyleName = designName
        // Prefetch parent tiles for smoother zoom, and cache rendered tiles.
        // Marker raster tiles are safe to cache because their URL carries a
        // `version` that is bumped whenever markers change (see
        // MapplsMarkerController.updateTileLayer), so a cached tile can never
        // be stale — while avoiding re-rendering identical marker PNG tiles on
        // every zoom in/out.
        mapView.prefetchesTiles = true
        mapView.tileCacheEnabled = true
        mapView.isScrollEnabled = state.uiSettings.scrollGesture
        mapView.isZoomEnabled = state.uiSettings.zoomGesture
        mapView.isRotateEnabled = state.uiSettings.rotateGesture
        mapView.isPitchEnabled = state.uiSettings.tiltGesture
        let initialCameraState = state.cameraPosition.toMapplsCameraState()
        // pitch を先に、zoom を後に。逆にすると傾けるたびに地図が遠ざかる
        // （`MapplsViewController.moveCamera` のコメント参照）。
        let initialCamera = mapView.camera
        initialCamera.centerCoordinate = initialCameraState.center
        initialCamera.heading = initialCameraState.bearing
        initialCamera.pitch = initialCameraState.tilt
        mapView.setCamera(initialCamera, animated: false)
        mapView.setCenter(
            initialCameraState.center,
            zoomLevel: initialCameraState.zoom,
            direction: initialCameraState.bearing,
            animated: false
        )

        let tapGesture = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleMapTap(_:)))
        tapGesture.cancelsTouchesInView = false
        mapView.addGestureRecognizer(tapGesture)

        let longPressGesture = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleMarkerLongPress(_:))
        )
        longPressGesture.minimumPressDuration = 0.2
        mapView.addGestureRecognizer(longPressGesture)

        // The bubbles go over the map as a sibling, not inside it: see MapHostView.
        let host = MapHostView<MGLMapView>(map: mapView, coordinator: context.coordinator)
        context.coordinator.mapView = mapView
        context.coordinator.bind(state: state, mapView: mapView)
        // android-sdk の MapView がコントローラ生成直後に setCameraRestriction するのと同じ位置。
        context.coordinator.applyCameraRestriction(cameraRestriction)
        // Ensure overlay controllers subscribe immediately (before the first updateUIView),
        // so early UI actions (e.g. tapping animation buttons) are not missed.
        MCLog.map("MapplsMapView.makeUIView updateContent markers=\(content.markers.count) bubbles=\(content.infoBubbles.count)")
        context.coordinator.updateContent(content)
        context.coordinator.updateInfoBubbleLayouts()
        return host
    }

    func updateUIView(_ host: MapHostView<MGLMapView>, context: Context) {
        let uiView = host.map
        // Every evaluation of the app's `body` lands here; most calls do
        // nothing. See `MapViewStyleHost.apply`.
        context.coordinator.applyStyle(style, onDiagnostics: onStyleDiagnostics)
        uiView.contentScaleFactor = UIScreen.main.scale
        uiView.layer.contentsScale = UIScreen.main.scale
        // デザインが実際に変わったときだけ setMapplsMapStyle を呼ぶ
        // （毎フレーム呼ぶとスタイル全体とマーカーが再読込されて極端に遅くなる）。
        let designName = state.mapDesignType.styleName
        if designName != context.coordinator.appliedStyleName, !designName.isEmpty,
           let mapplsView = uiView as? MapplsMap.MapplsMapView {
            mapplsView.setMapplsMapStyle(designName)
            context.coordinator.appliedStyleName = designName
        }
        // ジェスチャはここ（updateUIView）で直接適用する。SwiftUI の同期フックは常に
        // ネイティブビューを持っているのに対し、コントローラはまだ生成されていない／
        // まだ mapView を保持していないことがあり、その場合に設定が落ちる（実機の
        // UISettingsUITests が MapLibre/Mappls/Mapbox で検出）。
        // コントローラ側の `applyUISettings` は android-sdk と同じ API を提供するための
        // 命令的な入口で、同じ値を同じネイティブプロパティへ書く。
        uiView.isScrollEnabled = state.uiSettings.scrollGesture
        uiView.isZoomEnabled = state.uiSettings.zoomGesture
        uiView.isRotateEnabled = state.uiSettings.rotateGesture
        uiView.isPitchEnabled = state.uiSettings.tiltGesture
        // 制限値が変わったときだけ再適用する（毎フレーム native API を叩かない）。
        context.coordinator.applyCameraRestriction(cameraRestriction)
        MCLog.map("MapplsMapView.updateUIView updateContent markers=\(content.markers.count) bubbles=\(content.infoBubbles.count)")
        context.coordinator.updateContent(content)
        context.coordinator.updateInfoBubbleLayouts()
    }

    static func dismantleUIView(_ host: MapHostView<MGLMapView>, coordinator: Coordinator) {
        coordinator.disposeStyle()
        coordinator.unbind()
        host.map.delegate = nil
    }

    @MainActor
    final class Coordinator: MapViewCoordinatorBase<MapplsViewState>, MapplsMapViewDelegate {
        weak var mapView: MGLMapView?
        // updateUIView から applyUISettings を呼ぶため private を外している。
        private(set) var controller: MapplsViewController?
        private var markerController: MapplsMarkerController?
        private var groundImageController: MapplsGroundImageController?
        private var rasterController: MapplsRasterLayerController?
        private var circleController: MapplsCircleController?
        private var polylineController: MapplsPolylineController?
        private var polygonController: MapplsPolygonController?
        private var hullPolygonController: MapplsPolygonController?
        private var binder: MapViewBinder?
        private var infoBubbleCoordinator: InfoBubbleOverlayCoordinator?
        private var markerAnimationCoordinator: MarkerAnimationOverlayCoordinator?
        private lazy var strategyManager = StrategyMarkerManager<MGLPointFeature, MapplsMarkerRenderer>(
            makeRenderer: { [weak self] strategy in
                guard let mapView = self?.mapView else { fatalError("mapView unavailable") }
                let layer = MarkerLayer(
                    sourceId: "mapconductor-cluster-source-\(UUID().uuidString)",
                    layerId: "mapconductor-cluster-layer-\(UUID().uuidString)"
                )
                return MapplsMarkerRenderer(mapView: mapView, markerManager: strategy.markerManager, markerLayer: layer)
            },
            shouldAddMarkers: { [weak self] in self?.isStyleLoaded ?? false },
            currentCamera: { [weak self] in
                guard let self, let mapView = self.mapView else { return nil }
                return self.currentCameraPosition(from: mapView)
            }
        )
        private var isStyleLoaded = false
        /// android-sdk の `cameraRestriction?.let { controller.setCameraRestriction(it) }` 相当。
        /// 変化検知は `MapViewCoordinatorBase.applyCameraRestriction(_:to:)` が行う。
        func applyCameraRestriction(_ restriction: CameraRestriction?) {
            applyCameraRestriction(restriction, to: controller)
        }
        private weak var loadedStyle: MGLStyle?

        /// The style name currently applied to the map view. Used to reset the
        /// style only when the design changes (see updateUIView), not every frame.
        var appliedStyleName: String?

        func bind(state: MapplsViewState, mapView: MGLMapView) {
            // A strategy can be connected after mapViewDidFinishLoadingMap (the plugin drives
            // this now, during content assembly), so a freshly created renderer has to be given
            // the already-loaded style instead of waiting for a style callback that has passed.
            strategyManager.onRendererCreated = { [weak self] renderer in
                guard let self, self.isStyleLoaded, let style = self.mapView?.style else { return }
                renderer.onStyleLoaded(style)
                self.strategyManager.flush()
            }
            // Publish marker rendering as a map-scoped capability. Add-on modules resolve it
            // from the registry; this provider never learns that clustering exists.
            state.serviceRegistry.put(MarkerRenderingSupportKey.self, strategyManager)

            let controller = MapplsViewController(mapView: mapView)
            self.controller = controller
            state.setController(controller)
            // 拡張モジュール（ヒートマップ等）がオーバーレイコントローラを登録できるようにする。
            state.serviceRegistry.put(OverlayControllerRegistryKey.self, controller.overlayControllers)
            state.setMapViewHolder(controller.typedHolder)

            let markerController = MapplsMarkerController(mapView: mapView) { [weak self] id in
                self?.infoBubbleCoordinator?.updateInfoBubblePosition(for: id)
            }
            self.markerController = markerController

            let groundImageController = MapplsGroundImageController(mapView: mapView)
            self.groundImageController = groundImageController

            let rasterController = MapplsRasterLayerController(mapView: mapView)
            self.rasterController = rasterController

            let circleController = MapplsCircleController(mapView: mapView)
            self.circleController = circleController

            let polylineController = MapplsPolylineController(mapView: mapView)
            self.polylineController = polylineController

            let polygonController = MapplsPolygonController(mapView: mapView)
            self.polygonController = polygonController
            // Many polygons are drawn into raster tiles and shown as one raster
            // layer; taps still resolve against the original shapes.
            let polygonTiler = PolygonTiler()
            polygonTiler.onTemplate = { [weak rasterController] template, tileSize in
                if let template {
                    await rasterController?.upsert(state: PolygonTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterController?.removeById(PolygonTiler.layerId)
                }
            }
            polygonController.tiler = polygonTiler
            // Many polylines likewise, in their own raster layer in the polyline band
            // (under the natively drawn polylines); taps still resolve against the original lines.
            let polylineTiler = PolylineTiler()
            polylineTiler.onTemplate = { [weak rasterController] template, tileSize in
                if let template {
                    await rasterController?.upsert(state: PolylineTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterController?.removeById(PolylineTiler.layerId)
                }
            }
            polylineController.tiler = polylineTiler
            let circleTiler = CircleTiler()
            circleTiler.onTemplate = { [weak rasterController] template, tileSize in
                if let template {
                    await rasterController?.upsert(state: CircleTiler.rasterLayerState(template: template, tileSize: tileSize))
                } else {
                    await rasterController?.removeById(CircleTiler.layerId)
                }
            }
            circleController.tiler = circleTiler
            self.hullPolygonController = MapplsPolygonController(mapView: mapView)

            // クリックカスケードとスロット解決がここから kind で引く。
            // **登録を忘れるとタップに反応しなくなる。**
            controller.registerOverlayController(markerController)
            controller.registerOverlayController(circleController)
            controller.registerOverlayController(polylineController)
            controller.registerOverlayController(polygonController)
            controller.registerOverlayController(groundImageController)
            controller.registerOverlayController(rasterController)
            controller.clearOverlaysHandler = { [weak self] in await self?.clearOverlays() }

            let binder = MapViewBinder()
            self.binder = binder
            if let loadedStyle {
                applyLoadedStyle(loadedStyle)
            }
            let infoBubbleCoordinator = InfoBubbleOverlayCoordinator(
                container: infoBubbleContainer,
                project: { [weak self] point in
                    guard let mapView = self?.mapView else { return nil }
                    let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                    return mapView.convert(coordinate, toPointTo: mapView)
                },
                projectionGate: screenProjectionGate(feature: "InfoBubble"),
                resolveMarkerStateForIcon: { [weak markerController] id, bubbleMarker in
                    markerController?.getMarkerState(for: id) ?? bubbleMarker
                },
                iconMetrics: { [weak markerController] markerState in
                    let icon = markerController?.getIcon(for: markerState) ?? (markerState.icon ?? DefaultMarkerIcon()).toBitmapIcon()
                    return MarkerIconMetrics(size: icon.size, anchor: icon.anchor, infoAnchor: icon.infoAnchor)
                }
            )
            self.infoBubbleCoordinator = infoBubbleCoordinator

            // Screen-space marker animation layer: shares the info-bubble
            // container (inserted below the bubbles) and the map projection.
            markerAnimationCoordinator = MarkerAnimationOverlayCoordinator(
                container: infoBubbleContainer,
                project: { [weak self] point in
                    guard let mapView = self?.mapView else { return nil }
                    let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                    let p = mapView.convert(coordinate, toPointTo: mapView)
                    return (p.x.isFinite && p.y.isFinite) ? p : nil
                },
                projectionGate: screenProjectionGate(feature: "marker animation overlay"),
                store: binder.scope.markerAnimations
            )
            binder.bindOverlays(
                markers: OverlaySink(
                    add: { [weak markerController] in markerController?.submit($0) },
                    update: { [weak markerController] in await markerController?.update(state: $0) }
                ),
                circles: OverlaySink(circleController),
                polylines: OverlaySink(polylineController),
                polygons: OverlaySink(polygonController),
                groundImages: OverlaySink(
                    add: { [weak groundImageController] in groundImageController?.submit($0) },
                    update: { [weak groundImageController] in groundImageController?.update(state: $0) }
                ),
                rasterLayers: OverlaySink(rasterController),
                infoBubbles: infoBubbleCoordinator,
                markerAnimations: { [weak markerController] in markerController?.renderer.animationOverlay = $0 }
            )
        }

        /// android-sdk の `clearOverlays()` と同じく、各オーバーレイのコントローラを空にする。
        /// `controller.clearOverlaysHandler` から呼ばれる。
        func clearOverlays() async {
            await markerController?.clear()
            await polylineController?.clear()
            await polygonController?.clear()
            await groundImageController?.clear()
            await circleController?.clear()
            await rasterController?.clear()
            // strategy（クラスタリングなど）が描いたマーカーも消す。
            await state.serviceRegistry.clearMarkerRendering()
        }

        func unbind() {
            // 登録した capability を取り下げる。レジストリの持ち主は state で、ビューより長生きするため、
            // ここで外さないと破棄済みのコントローラを掴んだまま残る。
            state.serviceRegistry.removeProviderRegistrations()
            // Finishes the running marker animations and takes the bubbles off.
            binder?.unbindOverlays()
            binder = nil
            markerAnimationCoordinator?.unbind()
            markerAnimationCoordinator = nil
            infoBubbleCoordinator = nil
            // 登録済みオーバーレイコントローラ（拡張モジュール含む）を破棄する。
            controller?.destroy()
            state.setController(nil)
            state.setMapViewHolder(nil)
            controller = nil
            markerController?.unbind()
            markerController = nil
            groundImageController?.unbind()
            groundImageController = nil
            rasterController?.unbind()
            rasterController = nil
            circleController?.unbind()
            circleController = nil
            polylineController?.unbind()
            polylineController = nil
            polygonController?.unbind()
            polygonController = nil
            hullPolygonController?.unbind()
            hullPolygonController = nil
            strategyManager.clear()
            isStyleLoaded = false
            loadedStyle = nil
        }

        func updateContent(_ content: MapViewContent) {
            if let mapView {
                polylineController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
                circleController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
            }
            binder?.apply(content)
            markerController?.tilingOptions = binder?.scope.markerTilingOptions ?? .Default
            markerController?.refreshTilesIfServerMoved()
            polygonController?.tiler?.refreshIfServerMoved()
            if polylineController?.tiler?.setOptions(binder?.scope.polylineTilingOptions ?? .Default) == true { binder?.scope.polylineCollector.flush() }
            if circleController?.tiler?.setOptions(binder?.scope.circleTilingOptions ?? .Default) == true { binder?.scope.circleCollector.flush() }
            polylineController?.tiler?.refreshIfServerMoved()
            circleController?.tiler?.refreshIfServerMoved()
            for handler in content.polygonSyncHandlers {
                let hullController = hullPolygonController
                handler.bindPolygonSync { [weak hullController] states in
                    await hullController?.add(data: states)
                }
            }
            infoBubbleCoordinator?.updateAllLayouts()
        }

        // MARK: - MapplsMapViewDelegate（MGLMapViewDelegate を継承）

        nonisolated func mapView(_ mapView: MapplsMap.MapplsMapView, authorizationCompleted isSuccess: Bool, withError error: Error?) {
            // 認証エラー（コンフィグファイル不一致など）を残す。成功時は無音。
            if !isSuccess {
                MCLog.map("Mappls authorization failed: \(error?.localizedDescription ?? "unknown")")
            }
        }


        func mapView(_ mapView: MGLMapView, didFinishLoading style: MGLStyle) {
            // SDK が認証後に delegate を差し替えることがあるので、スタイルが載る
            // タイミングで再ラップする（差し替えが無ければ何もしない）
            MapplsNetworkBridge.install()
            isStyleLoaded = true
            loadedStyle = style
            applyLoadedStyle(style)
        }

        private func applyLoadedStyle(_ style: MGLStyle) {
            groundImageController?.onStyleLoaded(style)
            rasterController?.onStyleLoaded(style)
            polygonController?.onStyleLoaded(style)
            hullPolygonController?.onStyleLoaded(style)
            polylineController?.onStyleLoaded(style)
            circleController?.onStyleLoaded(style)
            markerController?.onStyleLoaded(style)
            // Re-emit collector-routed overlays now the style is ready, in case
            // add() ran before load (idempotent). Parity with Mapbox.
            binder?.flush()
            strategyManager.renderer?.onStyleLoaded(style)
            strategyManager.flush()
        }

        func mapViewDidFinishLoadingMap(_ mapView: MGLMapView) {
            performMapLoadedOnce {
                controller?.notifyMapInitialized()
                onMapLoaded?(state)
            }
            updateInfoBubbleLayouts()
        }

        /// ジェスチャーによるカメラ変更を範囲制限で拒否する（MapLibre と同じ仕組み）。
        /// このデリゲートはプログラム的なカメラ変更では呼ばれないため、そちらは
        /// `regionDidChangeAnimated` 側のクランプが担当する。
        func mapView(
            _ mapView: MGLMapView,
            shouldChangeFrom oldCamera: MGLMapCamera,
            to newCamera: MGLMapCamera,
            reason: MGLCameraChangeReason
        ) -> Bool {
            controller?.shouldAllowGestureCameraChange(
                from: oldCamera.centerCoordinate,
                to: newCamera.centerCoordinate
            ) ?? true
        }

        func mapView(_ mapView: MGLMapView, regionWillChangeAnimated animated: Bool) {
            let camera = currentCameraPosition(from: mapView)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMoveStart(camera)
            onCameraMoveStart?(camera)
            // Removed async Task calls to prevent crashes
            // Geometry layers don't need to respond to camera changes
            Task { [weak self] in
                await self?.strategyManager.onCameraChanged(camera)
            }
            updateInfoBubbleLayouts()
        }

        func mapViewRegionIsChanging(_ mapView: MGLMapView) {
            let camera = currentCameraPosition(from: mapView)
            state.updateCameraPosition(camera)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMove(camera)
            onCameraMove?(camera)
            // Removed async Task calls to prevent crashes
            // Geometry layers don't need to respond to camera changes
            Task { [weak self] in
                await self?.strategyManager.onCameraChanged(camera)
            }
            updateInfoBubbleLayouts()
        }

        func mapView(_ mapView: MGLMapView, regionDidChangeAnimated animated: Bool) {
            let camera = currentCameraPosition(from: mapView)
            // パン範囲の制限に違反していれば矩形内へ引き戻す（Mappls(MapLibre) iOS には
            // ネイティブの範囲制限 API が無いため）。再適用すると regionDidChange が再発火し、
            // そこでは補正不要になり通常フローへ進む。
            if controller?.applyCameraRestrictionCorrectionIfNeeded(camera) == true { return }
            state.updateCameraPosition(camera)
            polylineController?.setCurrentCameraPosition(camera)
            circleController?.setCurrentCameraPosition(camera)
            controller?.notifyCameraMoveEnd(camera)
            onCameraMoveEnd?(camera)
            // Removed async Task calls to prevent crashes
            // Geometry layers don't need to respond to camera changes
            Task { [weak self] in
                await self?.strategyManager.onCameraChanged(camera)
            }
            updateInfoBubbleLayouts()
        }

        @objc func handleMapTap(_ recognizer: UITapGestureRecognizer) {
            guard let mapView = mapView, recognizer.state == .ended else { return }
            let point = recognizer.location(in: mapView)

            // Ensure polyline hit-testing uses the current zoom even if no region-change callbacks have fired yet.
            polylineController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))
            circleController?.setCurrentCameraPosition(currentCameraPosition(from: mapView))

            if markerController?.handleTap(at: point) == true {
                updateInfoBubbleLayouts()
                return
            }
            if handleStrategyTap(at: point) {
                updateInfoBubbleLayouts()
                return
            }

            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            let geoPoint = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
            // circle → groundImage → polyline → polygon の一本道。
            // 順序と先勝ちはコアの dispatchOverlayTap が持つ。
            // 移行前はここで circle → polyline → polygon → groundImage の独自順だった。
            if controller?.dispatchOverlayTap(position: geoPoint) == true {
                updateInfoBubbleLayouts()
                return
            }
            controller?.notifyMapClick(geoPoint)
            onMapClick?(geoPoint)
        }

        @objc func handleMarkerLongPress(_ recognizer: UILongPressGestureRecognizer) {
            let handledByMarker = markerController?.handleLongPress(recognizer) ?? false
            if !handledByMarker, recognizer.state == .began, let mapView {
                let point = recognizer.location(in: mapView)
                let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                let geoPoint = GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
                controller?.notifyMapLongClick(geoPoint)
                onMapLongClick?(geoPoint)
            }
            updateInfoBubbleLayouts()
        }

        // MARK: - Helper Methods

        private func currentCameraPosition(from mapView: MGLMapView) -> MapCameraPosition {
            let visibleBounds = mapView.visibleCoordinateBounds
            let bounds = GeoRectBounds(
                southWest: GeoPoint(
                    latitude: visibleBounds.sw.latitude,
                    longitude: visibleBounds.sw.longitude,
                    altitude: 0
                ),
                northEast: GeoPoint(
                    latitude: visibleBounds.ne.latitude,
                    longitude: visibleBounds.ne.longitude,
                    altitude: 0
                )
            )
            // 4 隅の逆投影は全プロバイダ共通なのでコアの buildVisibleRegion を使う。
            // bounds だけはネイティブの visibleCoordinateBounds の方が正確なので差し替える。
            let corners = MapplsMapViewHolder(mapView: mapView).buildVisibleRegion()
            let visibleRegion = VisibleRegion(
                bounds: bounds,
                nearLeft: corners?.nearLeft,
                nearRight: corners?.nearRight,
                farLeft: corners?.farLeft,
                farRight: corners?.farRight
            )
            // 地図の中心はパディングの分ずらしてある。ターゲット（パディングを除いた領域の中央）へ戻す。
            // 画面内なら地図の投影で直接読む。画面の外（パディングが地図より大きい）なら計算で戻す。
            // 地図は安全領域の内側の中央を中心にしているので、計算は安全領域から測ったパディングで行う。
            let raw = mapView.toMapCameraPosition(
                logicalTiltHint: controller?.lastLogicalTilt,
                visibleRegion: visibleRegion
            )
            let paddings = controller?.lastPaddings
            let size = mapView.bounds.size
            let computed = CameraPaddingEmulation.target(
                forCameraCenter: raw.position,
                camera: raw,
                paddings: MapplsViewController.safeAreaRelative(paddings, on: mapView),
                fov: mapplsVerticalFieldOfView,
                viewportSize: size
            )
            return CameraPaddingEmulation.restored(
                raw,
                paddings: paddings,
                fov: mapplsVerticalFieldOfView,
                viewportSize: size,
                unproject: { point in
                    guard mapView.bounds.contains(point) else { return computed }
                    let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
                    return GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
                }
            )
        }

        fileprivate func updateInfoBubbleLayouts() {
            infoBubbleCoordinator?.updateAllLayouts()
        }

        private func handleStrategyTap(at point: CGPoint) -> Bool {
            guard let markerId = strategyManager.renderer?.markerId(at: point),
                  let state = strategyManager.controller?.markerManager.getEntity(markerId)?.state,
                  state.clickable else { return false }
            strategyManager.controller?.dispatchClick(state)
            return true
        }

        private func geoPoint(at point: CGPoint, mapView: MGLMapView) -> GeoPoint? {
            guard !mapView.bounds.isEmpty else { return nil }
            let coordinate = mapView.convert(point, toCoordinateFrom: mapView)
            return GeoPoint(latitude: coordinate.latitude, longitude: coordinate.longitude, altitude: 0)
        }
    }
}
