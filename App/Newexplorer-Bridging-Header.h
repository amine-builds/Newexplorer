// C code that Swift calls: the STEP/IGES reader (CADMesh.h), Manifold preview kernel (SCADManifold.h), OpenSCAD B-Rep STEP kernel (SCADShape.h), and pure-Rust SMB2/3 client (nx_smb_rust.h).
#include "CADMesh.h"
#include "SCADManifold.h"
#include "SCADShape.h"
#include "../RustSMB/include/nx_smb_rust.h"

// Keep UIKit exceptions inside Objective-C. Swift can handle the ordinary refusal.
#ifdef __OBJC__
#import <Foundation/Foundation.h>
static inline BOOL NXTryActionValue(NSObject * _Nonnull action, NSString * _Nonnull key, id _Nonnull value) {
    @try {
        [action setValue:value forKey:key];
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}
static inline id _Nullable NXActionValue(NSObject * _Nonnull action, NSString * _Nonnull key) {
    @try {
        return [action valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}
#endif
