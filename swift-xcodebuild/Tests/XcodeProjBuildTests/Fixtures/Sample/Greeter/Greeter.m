#import "Greeter.h"
#import "GreeterPrivate.h"
#include "util.h"

#ifndef SAMPLE_FROM_XCCONFIG
#error "Shared.xcconfig wasn't applied"
#endif

NSString *GreeterGreeting(NSString *name) {
  return [NSString stringWithFormat:@"Hello, %@%c", name, utilities_punctuation()];
}

NSString *GreeterVersion(void) { return @"1.0"; }
