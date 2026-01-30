//
//  Renderer.swift
//  SDF-Sculpting
//
//  Created by Derrick Hsu on 1/30/26.
//

import Foundation
import CompositorServices
import Metal
import MetalKit
import simd
import Spatial


// The 256 byte aligned size of our uniform structure
nonisolated let alignedUniformsSize = (MemoryLayout<Uniforms>.stride + 0xFF) & -0x100
nonisolated let maxBuffersInFlight = 3

enum RendererError: Error {
    case badVertexDescriptor
}

extension LayerRenderer.Clock.Instant.Duration {
    var timeInterval: TimeInterval {
        let nanoseconds = TimeInterval(components.attoseconds / 1_000_000_000)
        return TimeInterval(components.seconds) + (nanoseconds / TimeInterval(NSEC_PER_SEC))
    }
}

final class RendererTaskExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "RenderThreadQueue", qos: .userInteractive)

    func enqueue(_ job: UnownedJob) {
        queue.async {
          job.runSynchronously(on: self.asUnownedSerialExecutor())
        }
    }

    func asUnownedSerialExecutor() -> UnownedTaskExecutor {
        return UnownedTaskExecutor(ordinary: self)
    }

    static var shared: RendererTaskExecutor = RendererTaskExecutor()
}

actor Renderer {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    
    var pipelineState: MTLRenderPipelineState
    var depthState: MTLDepthStencilState
    var SDFTexture: MTLTexture
    var SDFSampler: MTLSamplerState
    var SDFVolume: Data
    
    //var dynamicUniformBuffer: MTLBuffer
    //var uniformBufferOffset = 0
    //var uniformBufferIndex = 0
    //var uniforms: UnsafeMutablePointer<UniformsArray>
    //var memorylessTargetIndex: Int = 0
    //var memorylessTargets: [(color: MTLTexture, depth: MTLTexture)?]
    let alignedUniformStride: Int
    let uniformBuffer: MTLBuffer
    let vertexBuffer: MTLBuffer
    let indexBuffer: MTLBuffer
    var indexCount: Int
    let vertexDescriptor: MTLVertexDescriptor
    
    let inFlightSemaphore = DispatchSemaphore(value: maxBuffersInFlight)
    
    let arSession: ARKitSession
    let worldTracking: WorldTrackingProvider
    let layerRenderer: LayerRenderer
    let appModel: AppModel
    
    let rasterSampleCount: Int
    
    var modelFilename: String = "MyModel"
    var modelFileextension: String = "sdf"
    
    init(_ layerRenderer: LayerRenderer, appModel: AppModel) {
        
        //assign and create device, command queue
        self.layerRenderer = layerRenderer
        self.device = layerRenderer.device
        self.commandQueue = self.device.makeCommandQueue()!
        self.appModel = appModel
        
        let device = self.device
        if device.supports32BitMSAA && device.supportsTextureSampleCount(4) {
            rasterSampleCount = 4
        } else {
            rasterSampleCount = 1
        }
        
        //Assign and create buffers
        /*
        let uniformBufferSize = alignedUniformsSize * maxBuffersInFlight
        self.dynamicUniformBuffer = self.device.makeBuffer(length:uniformBufferSize,
                                                           options:[MTLResourceOptions.storageModeShared])!

        self.dynamicUniformBuffer.label = "UniformBuffer"

        self.memorylessTargets = .init(repeating: nil, count: maxBuffersInFlight)

        uniforms = UnsafeMutableRawPointer(dynamicUniformBuffer.contents()).bindMemory(to:UniformsArray.self, capacity:1)
        
        */
        //Create Uniform Buffer - use stride * 2 for 2 renders, one for each eye
        self.alignedUniformStride = (MemoryLayout<Uniforms>.stride + 0xFF) & ~0xFF
        guard let ub = device.makeBuffer(length: alignedUniformStride * 2, options: [.storageModeShared]) else {
            fatalError("Failed to create uniform buffer.")
        }
        self.uniformBuffer = ub
        
        
        //Create Vertex Buffer - using vertexes of cube
        let v: [Vertex] = [
            .init(position: [-1.0, -1.0, 1.0]),
            .init(position: [1.0, -1.0, 1.0]),
            .init(position: [1.0, 1.0, 1.0]),
            .init(position: [-1.0, 1.0, 1.0]),
            .init(position: [-1.0, -1.0, -1.0]),
            .init(position: [1.0, -1.0, -1.0]),
            .init(position: [1.0, 1.0, -1.0]),
            .init(position: [-1.0, 1.0, -1.0]),
        ]
        
        self.vertexBuffer = device.makeBuffer(
            bytes: v,
            length: MemoryLayout<Vertex>.stride * v.count,
            options: [])!
        
        //Create index buffer - faces of cube
        let i: [UInt16] = [
            0, 1, 2, 2, 3, 0, // Front
            5, 4, 7, 7, 6, 5, // Back
            4, 0, 3, 3, 7, 4, // Left
            1, 5, 6, 6, 2, 1, // Right
            3, 2, 6, 6, 7, 3, // Top
            4, 5, 1, 1, 0, 4, // Bottom
        ]
        
        self.indexBuffer = device.makeBuffer(
            bytes: i,
            length: MemoryLayout<UInt16>.stride * i.count,
            options: [])!
        
        self.indexCount = i.count
        
        let vd = MTLVertexDescriptor()
        vd.attributes[0].format = .float3
        vd.attributes[0].offset = 0
        vd.attributes[0].bufferIndex = 0
        vd.layouts[0].stride = MemoryLayout<Vertex>.stride
        vd.layouts[0].stepFunction = .perVertex
        self.vertexDescriptor = vd
        
        // Setup Pipeline State
        guard let library = device.makeDefaultLibrary() else {
            fatalError("Failed to load default Metal library (did you add Shaders.metal to the target?).")
        }
        
        print(library.functionNames)
        
        guard
            let vs = library.makeFunction(name: "SDFVertexShader"),
            let fs = library.makeFunction(name: "SDFFragmentShader")
        else {
            fatalError("Missing shader functions. Check function names in Shaders.metal.")
        }
        
        let renderDesc = MTLRenderPipelineDescriptor()
        renderDesc.vertexFunction = vs //vertex shader
        renderDesc.fragmentFunction = fs //fragement shader
        renderDesc.vertexDescriptor = vertexDescriptor
        renderDesc.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
        renderDesc.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
       //renderDesc.sampleCount = rasterSampleCount

        do {
            self.pipelineState = try device.makeRenderPipelineState(descriptor: renderDesc)
        } catch {
            fatalError("Failed to create pipeline state: \(error)")
        }
        
        /* //Create pipeline state using buildRenderPipline function instead of
        do {
            pipelineState = try Renderer.buildRenderPipeline(device: device,
                                                                       layerRenderer: layerRenderer,
                                                                       rasterSampleCount: rasterSampleCount,
                                                                       vertexDescriptor: vertexDescriptor)
        } catch {
            fatalError("Unable to compile render pipeline state.  Error info: \(error)")
        }*/
        
        
        /* Compute Shader
        guard let cs = library.makeFunction(name: "SDFFragmentShader") else {
            fatalError("Missing compute shader function 'cs_edit_sdf'. Ensure Compute.metal is in the target.")
        }*/
        
        
        
        
        //Create Depth Stencil State using depthstate Descriptor
        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .greater
        depthDesc.isDepthWriteEnabled = true
        self.depthState = device.makeDepthStencilState(descriptor:depthDesc)!
        
        //Load sample 3D model
        guard let url = Bundle.main.url(forResource: modelFilename, withExtension: modelFileextension) else {
            fatalError("Missing sdf in app bundle.")
        }
        let volumeData: Data
        do {
            volumeData = try Data(contentsOf: url, options: [.mappedIfSafe])
        } catch {
            fatalError("Failed to read sdf.bin: \(error)")
        }
        let expectedBytes = 256 * 256 * 256 * MemoryLayout<Float>.size
        guard volumeData.count == expectedBytes else {
            fatalError("sdf size mismatch: got \(volumeData.count), expected \(expectedBytes)")
        }
        
        self.SDFVolume = volumeData
        self.SDFTexture = Renderer.makeSDF3DTexture(device: self.device, width: 256, height: 256, depth: 256, volumeData: SDFVolume)
        self.SDFSampler = Renderer.makeLinearClampSampler(device: self.device)
        
        worldTracking = WorldTrackingProvider()
        arSession = ARKitSession()

    }
    
    //start AR Session
    private func startARSession() async {
        do {
            try await arSession.run([worldTracking])
        } catch {
            fatalError("Failed to initialize ARSession")
        }
    }
    
    ///MEMORY BUFFER AND STATE FUNCTIONS
    /*
    //Update Buffer State
    private func updateDynamicBufferState() {
        /// Update the state of our uniform buffers before rendering

        uniformBufferIndex = (uniformBufferIndex + 1) % maxBuffersInFlight

        uniformBufferOffset = alignedUniformsSize * uniformBufferIndex

        uniforms = UnsafeMutableRawPointer(dynamicUniformBuffer.contents() + uniformBufferOffset).bindMemory(to:UniformsArray.self, capacity:1)
    }
    
    //Update Targets
    private func memorylessRenderTargets(drawable: LayerRenderer.Drawable) -> (color: MTLTexture, depth: MTLTexture) {

        func renderTarget(resolveTexture: MTLTexture, cachedTexture: MTLTexture?) -> MTLTexture {
            if let cachedTexture,
               resolveTexture.width == cachedTexture.width && resolveTexture.height == cachedTexture.height {
                return cachedTexture
            } else {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: resolveTexture.pixelFormat,
                                                                          width: resolveTexture.width,
                                                                          height: resolveTexture.height,
                                                                          mipmapped: false)
                descriptor.usage = .renderTarget
                descriptor.textureType = .type2DMultisampleArray
                descriptor.sampleCount = rasterSampleCount
                descriptor.storageMode = .memoryless
                descriptor.arrayLength = resolveTexture.arrayLength
                return resolveTexture.device.makeTexture(descriptor: descriptor)!
            }
        }

        memorylessTargetIndex = (memorylessTargetIndex + 1) % maxBuffersInFlight
        
        let cachedTargets = memorylessTargets[memorylessTargetIndex]
        let newTargets = (renderTarget(resolveTexture: drawable.colorTextures[0], cachedTexture: cachedTargets?.color),
                          renderTarget(resolveTexture: drawable.depthTextures[0], cachedTexture: cachedTargets?.depth))

        memorylessTargets[memorylessTargetIndex] = newTargets

        return newTargets
    }
    
     
    
    //Updating the game state
    private func updateGameState(drawable: LayerRenderer.Drawable, deviceAnchor: DeviceAnchor?) {
        /// Update any game state before rendering
        
        /* Below code snippet from Metal RayMarching - rotates a trechet arc
        let modelMatrix =  matrix4x4_rotation(radians: -.pi/2, axis: [0, 1, 0])
        let simdDeviceAnchor = deviceAnchor?.originFromAnchorTransform ?? matrix_identity_float4x4

        func uniforms(forViewIndex viewIndex: Int) -> Uniforms {
            let view = drawable.views[viewIndex]
            let viewMatrix = (simdDeviceAnchor * view.transform).inverse
            let projection = drawable.computeProjection(viewIndex: viewIndex)

            return Uniforms(viewProj: projection,
                            model: viewMatrix * modelMatrix)
        }

        self.uniforms[0].uniforms.0 = uniforms(forViewIndex: 0)
        if drawable.views.count > 1 {
            self.uniforms[0].uniforms.1 = uniforms(forViewIndex: 1)
        }*/
    }
     */
    
    
    ///RENDER FUNCTIONS
    //Build a render pipeline object
    static func buildRenderPipeline(device: MTLDevice,
                                              layerRenderer: LayerRenderer,
                                            rasterSampleCount: Int,
                                              vertexDescriptor: MTLVertexDescriptor) throws -> MTLRenderPipelineState {
        
        guard let library = device.makeDefaultLibrary() else {
            fatalError("Failed to load default Metal library. Did you add Shaders.metal to the target?")
        }
        print(library.functionNames)
        guard
            let vertexFunction = library.makeFunction(name: "SDFVertexShader"),
            let fragmentFunction = library.makeFunction(name: "SDFFragmentShader")
        else {
            fatalError("Missing shader functions. Check function names in Shaders.metal.")
        }

        let pipelineDescriptor = MTLRenderPipelineDescriptor()
        pipelineDescriptor.label = "RenderPipeline"
        pipelineDescriptor.vertexFunction = vertexFunction
        pipelineDescriptor.fragmentFunction = fragmentFunction
        pipelineDescriptor.vertexDescriptor = vertexDescriptor
        pipelineDescriptor.rasterSampleCount = rasterSampleCount

        pipelineDescriptor.colorAttachments[0].pixelFormat = layerRenderer.configuration.colorFormat
        pipelineDescriptor.depthAttachmentPixelFormat = layerRenderer.configuration.depthFormat
        
        pipelineDescriptor.maxVertexAmplificationCount = layerRenderer.properties.viewCount

        return try device.makeRenderPipelineState(descriptor: pipelineDescriptor)
    }
    
    //start the render loop
    @MainActor
    static func startRenderLoop(_ layerRenderer: LayerRenderer, appModel: AppModel) {
        Task(executorPreference: RendererTaskExecutor.shared) {
            let renderer = Renderer(layerRenderer, appModel: appModel)
            await renderer.startARSession()
            await renderer.renderLoop()
        }
    }
    
    //Function to render each frame
    func renderFrame() {
        /// Per frame updates hare
        
        /// //IMPORTANT: Check world tracking before querying frame, add sleep to delay
        guard worldTracking.state == .running else {
            // Sleep briefly to avoid spinning when not ready
            Thread.sleep(forTimeInterval: 0.01)
            return
        }
        
        guard let frame = layerRenderer.queryNextFrame() else { return }
        
        frame.startUpdate()
        // Perform frame independent work

        frame.endUpdate()

        guard let timing = frame.predictTiming() else { return }
        LayerRenderer.Clock().wait(until: timing.optimalInputTime)

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            fatalError("Failed to create command buffer")
        }

        guard let drawable = frame.queryDrawable() else { return }

        _ = inFlightSemaphore.wait(timeout: DispatchTime.distantFuture)

        frame.startSubmission()

        let time = LayerRenderer.Clock.Instant.epoch.duration(to: drawable.frameTiming.presentationTime).timeInterval
        let deviceAnchor = worldTracking.queryDeviceAnchor(atTimestamp: time)
        
        //IMPORTANT: Set the device anchor on the drawable - required for the frame to be presented
        drawable.deviceAnchor = deviceAnchor
        
        //Set matrices
        let originFromDevice = deviceAnchor!.originFromAnchorTransform

        let semaphore = inFlightSemaphore
        commandBuffer.addCompletedHandler { (_ commandBuffer)-> Swift.Void in
            semaphore.signal()
        }

        //self.updateDynamicBufferState()
        //self.updateGameState(drawable: drawable, deviceAnchor: deviceAnchor)
        
        // Build a shared model transform for this frame.
        let model = simd_float4x4(translation: SIMD3<Float>(0, 0, -1.5))
        let invModel = simd_inverse(model)
        
        //Drawable assign Render Pass Descriptor
        for i in 0..<min(drawable.views.count, 2) {
            
            print("Draw count: \(drawable.views.count)")
            print("Color  count: \(drawable.colorTextures.count)")
            print("Depth count: \(drawable.depthTextures.count)")
            
            //temporary varaibles
            let colorTex = drawable.colorTextures[i]
            let viewport = drawable.views[i].textureMap.viewport
            let viewFromDevice = drawable.views[i].transform
            let originFromEye = originFromDevice * viewFromDevice

            let proj = drawable.computeProjection(convention: .rightUpBack, viewIndex: i)
            let invProj = simd_inverse(proj)

            let worldFromEye = originFromDevice * viewFromDevice
            let eyeFromWorld = simd_inverse(worldFromEye)
            let viewProj = proj * eyeFromWorld
            
            let cameraPosWorld = SIMD3<Float>(worldFromEye.columns.3.x,
                                              worldFromEye.columns.3.y,
                                              worldFromEye.columns.3.z)
            
            // Write uniforms at a distinct offset per eye.
            var uniforms = Uniforms(
                resolution: SIMD3(256.0, 256.0, 256.0),
                originFromEye: originFromEye,
                minBounds: SIMD3(-1.0, -1.0, -1.0),
                maxBounds: SIMD3( 1.0,  1.0,  1.0),
                position: cameraPosWorld,
                viewProj: viewProj,
                model: model,
                invModel: invModel,
                //fingerTipWorld: fingerTipWorld,
                //fingerTipRadius: fingerRadius
            )
            let offset = alignedUniformStride * i
            memcpy(uniformBuffer.contents().advanced(by: offset), &uniforms, MemoryLayout<Uniforms>.stride)
            
            let renderDesc = MTLRenderPassDescriptor()
            renderDesc.colorAttachments[0].texture = colorTex
            renderDesc.colorAttachments[0].loadAction = .clear
            renderDesc.colorAttachments[0].storeAction = .store
            // For mixed immersion, alpha=0 means transparent (passthrough visible)
            // For full immersion, alpha=1 means opaque background
            renderDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            
            // Depth attachment is REQUIRED for mixed immersion - compositor uses it for blending
            let depthTex = drawable.depthTextures[i]
            renderDesc.depthAttachment.texture = depthTex
            renderDesc.depthAttachment.loadAction = .clear
            renderDesc.depthAttachment.storeAction = .store
            renderDesc.depthAttachment.clearDepth = 0.0  // Reverse-Z: 0 = far, 1 = near
            
            guard let renderEnc = commandBuffer.makeRenderCommandEncoder(descriptor: renderDesc) else { continue }
            renderEnc.setRenderPipelineState(pipelineState)
            renderEnc.setDepthStencilState(depthState)
            renderEnc.setCullMode(.none)
            renderEnc.setFrontFacing(.counterClockwise)
            renderEnc.setViewport(viewport)
            renderEnc.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
            renderEnc.setVertexBuffer(uniformBuffer, offset: offset, index: 1)
            renderEnc.setFragmentBuffer(uniformBuffer, offset: offset, index: 1)
            renderEnc.setFragmentTexture(self.SDFTexture, index: 0)
            renderEnc.setFragmentSamplerState(self.SDFSampler, index: 0)
            // Full-screen triangle (no vertex buffer needed).
            renderEnc.drawIndexedPrimitives(type: .triangle,
                                      indexCount: indexCount,
                                      indexType: .uint16,
                                      indexBuffer: indexBuffer,
                                      indexBufferOffset: 0)
            renderEnc.endEncoding()
            
        }
        
        
        /* OLD CODE
        let renderPassDescriptor = MTLRenderPassDescriptor()
         
        if rasterSampleCount > 1 {
            let renderTargets = memorylessRenderTargets(drawable: drawable)
            renderPassDescriptor.colorAttachments[0].resolveTexture = drawable.colorTextures[0]
            renderPassDescriptor.colorAttachments[0].texture = renderTargets.color
            renderPassDescriptor.depthAttachment.resolveTexture = drawable.depthTextures[0]
            renderPassDescriptor.depthAttachment.texture = renderTargets.depth

            renderPassDescriptor.colorAttachments[0].storeAction = .multisampleResolve
            renderPassDescriptor.depthAttachment.storeAction = .multisampleResolve
        } else {
            renderPassDescriptor.colorAttachments[0].texture = drawable.colorTextures[0]
            renderPassDescriptor.depthAttachment.texture = drawable.depthTextures[0]

            renderPassDescriptor.colorAttachments[0].storeAction = .store
            renderPassDescriptor.depthAttachment.storeAction = .store
        }

        renderPassDescriptor.colorAttachments[0].loadAction = .clear
        renderPassDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
        renderPassDescriptor.depthAttachment.loadAction = .clear
        renderPassDescriptor.depthAttachment.clearDepth = 0.0
        renderPassDescriptor.rasterizationRateMap = drawable.rasterizationRateMaps.first
        if layerRenderer.configuration.layout == .layered {
            renderPassDescriptor.renderTargetArrayLength = drawable.views.count
        }
        

        /// Final pass rendering code here
        guard let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPassDescriptor) else {
            fatalError("Failed to create render encoder")
        }

        renderEncoder.label = "Primary Render Encoder"
        renderEncoder.pushDebugGroup("Draw Box")
//        renderEncoder.setCullMode(.back)
        renderEncoder.setCullMode(.front)
        renderEncoder.setFrontFacing(.counterClockwise)
        renderEncoder.setRenderPipelineState(pipelineState)
        renderEncoder.setDepthStencilState(depthState)
        renderEncoder.setVertexBuffer(vertexBuffer, offset:0, index: 0)
        renderEncoder.setFragmentBuffer(dynamicUniformBuffer, offset: uniformBufferOffset, index: 1)
        renderEncoder.setFragmentTexture(self.SDFTexture, index: 0)
        renderEncoder.setFragmentSamplerState(self.SDFSampler, index: 0)
        renderEncoder.drawIndexedPrimitives(type: .triangle,
                                  indexCount: indexCount,
                                  indexType: .uint16,
                                  indexBuffer: indexBuffer,
                                  indexBufferOffset: 0)

        let viewports = drawable.views.map { $0.textureMap.viewport }

        renderEncoder.setViewports(viewports)

        if drawable.views.count > 1 {
            var viewMappings = (0..<drawable.views.count).map {
                MTLVertexAmplificationViewMapping(viewportArrayIndexOffset: UInt32($0),
                                                  renderTargetArrayIndexOffset: UInt32($0))
            }
            renderEncoder.setVertexAmplificationCount(viewports.count, viewMappings: &viewMappings)
        }
         

        renderEncoder.popDebugGroup()
        renderEncoder.endEncoding()
         */
        
        drawable.encodePresent(commandBuffer: commandBuffer)

        commandBuffer.commit()

        frame.endSubmission()
    }//end Render frame
    
    
    //Render loop - checks if immersive State is open
    func renderLoop() {
        while true {
            if layerRenderer.state == .invalidated {
                print("Layer is invalidated")
                Task { @MainActor in
                    appModel.immersiveSpaceState = .closed
                }
                return
            } else if layerRenderer.state == .paused {
                Task { @MainActor in
                    appModel.immersiveSpaceState = .inTransition
                }
                layerRenderer.waitUntilRunning()
                continue
            } else {
                Task { @MainActor in
                    if appModel.immersiveSpaceState != .open {
                        appModel.immersiveSpaceState = .open
                    }
                }
                autoreleasepool {
                    self.renderFrame()
                }
            }
        }
    }
    
    //Function for render frame
    
    
    
    ///HELPER FUNCTIONS FOR SDF RESOURCES
    //Load Raw Data
    static func loadFloat32Volume(url: URL, width: Int, height: Int, depth: Int) throws -> Data {
        let data = try Data(contentsOf: url)
        let expectedBytes = width * height * depth * MemoryLayout<Float>.size
        precondition(data.count == expectedBytes, "Volume size mismatch: got \(data.count), expected \(expectedBytes)")
        return data
    }

    //Make SDF Texture
    static func makeSDF3DTexture(device: MTLDevice,
                          width: Int, height: Int, depth: Int,
                          volumeData: Data) -> MTLTexture
    {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D //DH - creates a 3D texture
        desc.pixelFormat = .r32Float
        desc.width = width
        desc.height = height
        desc.depth = depth
        desc.mipmapLevelCount = 1
        desc.usage = [.shaderRead, .shaderWrite]

        // .shared allows CPU upload via replaceRegion; .private is faster for rendering but requires a blit upload.
        desc.storageMode = .shared

        let tex = device.makeTexture(descriptor: desc)!
        let bytesPerRow = width * MemoryLayout<Float>.size
        let bytesPerImage = bytesPerRow * height
        
        //DH - what is going on here?
        volumeData.withUnsafeBytes { raw in
            let region = MTLRegion(origin: MTLOrigin(x: 0, y: 0, z: 0),
                                   size: MTLSize(width: width, height: height, depth: depth))
            tex.replace(region: region,
                        mipmapLevel: 0,
                        slice: 0,
                        withBytes: raw.baseAddress!,
                        bytesPerRow: bytesPerRow,
                        bytesPerImage: bytesPerImage)
        }

        return tex
    }

    //Make Linear Clamp Sampler
    static func makeLinearClampSampler(device: MTLDevice) -> MTLSamplerState {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear
        d.magFilter = .linear
        d.mipFilter = .notMipmapped
        d.sAddressMode = .clampToEdge
        d.tAddressMode = .clampToEdge
        d.rAddressMode = .clampToEdge
        return device.makeSamplerState(descriptor: d)!
    }
    
}


//EXTENSIONS
extension simd_float4x4 {
    init(translation t: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.3 = SIMD4<Float>(t.x, t.y, t.z, 1)
    }
    init(scale s: SIMD3<Float>) {
        self = matrix_identity_float4x4
        columns.0.x = s.x
        columns.1.y = s.y
        columns.2.z = s.z
    }
}

////HELPER MATH FUNCTIONS
func matrix4x4_rotation(radians: Float, axis: SIMD3<Float>) -> matrix_float4x4 {
    let unitAxis = normalize(axis)
    let ct = cosf(radians)
    let st = sinf(radians)
    let ci = 1 - ct
    let x = unitAxis.x, y = unitAxis.y, z = unitAxis.z
    return matrix_float4x4.init(columns:(vector_float4(    ct + x * x * ci, y * x * ci + z * st, z * x * ci - y * st, 0),
                                         vector_float4(x * y * ci - z * st,     ct + y * y * ci, z * y * ci + x * st, 0),
                                         vector_float4(x * z * ci + y * st, y * z * ci - x * st,     ct + z * z * ci, 0),
                                         vector_float4(                  0,                   0,                   0, 1)))
}

func matrix4x4_translation(_ translationX: Float, _ translationY: Float, _ translationZ: Float) -> matrix_float4x4 {
    return matrix_float4x4.init(columns:(vector_float4(1, 0, 0, 0),
                                         vector_float4(0, 1, 0, 0),
                                         vector_float4(0, 0, 1, 0),
                                         vector_float4(translationX, translationY, translationZ, 1)))
}

func radians_from_degrees(_ degrees: Float) -> Float {
    return (degrees / 180) * .pi
}


//Redefine Structs for Uniforms and Uniforms Array, also in ShaderTypes.h
struct Uniforms {
    var resolution: SIMD3<Float>
    var _pad: Float = 0
    var originFromEye: simd_float4x4
    var minBounds: SIMD3<Float>
    var _pad2: Float = 0
    var maxBounds: SIMD3<Float>
    var _pad3: Float = 0
    var position: SIMD3<Float>
    var _pad4: Float = 0
    var viewProj: simd_float4x4
    var model: simd_float4x4
    var invModel: simd_float4x4
}

struct UniformsArray {
    var uniforms: [Uniforms]
}
