// Copyright 2026 ScreenSwoop Contributors
// Licensed under the ScreenSwoop Community License 1.0

import CoreMediaIO
import Foundation

let source = try CameraProvider(bundle: .main)
CMIOExtensionProvider.startService(provider: source.provider)
CFRunLoopRun()
