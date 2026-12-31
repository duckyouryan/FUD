#import <Foundation/Foundation.h>

// One macro for every user-facing string. Strings live in
// Resources/{en,ru}.lproj/Localizable.strings; English is the base.
#define L(key) NSLocalizedString(key, nil)
