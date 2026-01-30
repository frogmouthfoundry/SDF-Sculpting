//
//  ContentView.swift
//  SDF-Sculpting
//
//  Created by Derrick Hsu on 1/30/26.
//

import SwiftUI
import RealityKit
import RealityKitContent

struct ContentView: View {
    
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    @State private var immersiveSpaceActive = false

    @State private var enlarge = false

    var body: some View {
        
        VStack{
            
            RealityView { content in
                // Add the initial RealityKit content
                if let scene = try? await Entity(named: "Scene", in: realityKitContentBundle) {
                    content.add(scene)
                }
            }
            
            VStack(spacing: 20) {
                Text("SDF Renderer")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                
                Text("A real-time volumetric renderer using Signed Distance Fields")
                    .font(.body)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                
                Toggle("Enter Sculpting Mode", isOn: $immersiveSpaceActive)
                    .toggleStyle(.button)
                    .onChange(of: immersiveSpaceActive) { _, isActive in
                        Task {
                            if isActive {
                                await openImmersiveSpace(id: "Immersive")
                            } else {
                                await dismissImmersiveSpace()
                            }
                        }
                    }
                    .padding()
            }
            .frame(width: 400, height: 300)
            .padding()
        }
    }
}

#Preview(windowStyle: .volumetric) {
    ContentView()
        .environment(AppModel())
}
