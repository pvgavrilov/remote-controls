// The release ZIP is data until the extracted app has passed signature checks.
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#import <stdio.h>

static NSString *const ReleasesURL = @"https://github.com/pvgavrilov/macindows/releases/";
static const NSUInteger UpdateLimit = 32 * 1024 * 1024;

static BOOL Matches(NSString *value, NSString *pattern) {
    return [value isKindOfClass:NSString.class] &&
        [[NSPredicate predicateWithFormat:@"SELF MATCHES %@", pattern] evaluateWithObject:value];
}

static NSDictionary *ReleaseAsset(NSDictionary *release, NSString *version) {
    if (!Matches(version, @"[0-9]+([.][0-9]+){1,2}") ||
        ![release[@"assets"] isKindOfClass:NSArray.class]) return nil;
    NSString *name = [NSString stringWithFormat:@"Macindows-%@-macOS-arm64.zip", version];
    for (NSDictionary *asset in release[@"assets"]) {
        if ([asset isKindOfClass:NSDictionary.class] && [asset[@"name"] isEqual:name] &&
            Matches(asset[@"digest"], @"sha256:[a-f0-9]{64}") &&
            [asset[@"size"] isKindOfClass:NSNumber.class] &&
            [asset[@"size"] unsignedLongLongValue] > 0 && [asset[@"size"] unsignedLongLongValue] <= UpdateLimit)
            return asset;
    }
    return nil;
}

static BOOL MatchesDownload(NSURL *file, NSDictionary *asset) {
    NSNumber *size = nil;
    if (![file getResourceValue:&size forKey:NSURLFileSizeKey error:NULL] ||
        ![size isEqual:asset[@"size"]] || size.unsignedLongLongValue > UpdateLimit) return NO;
    NSData *data = [NSData dataWithContentsOfURL:file];
    if (!data.length || data.length > UpdateLimit) return NO;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithString:@"sha256:"];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return [hex isEqual:asset[@"digest"]];
}

// Only stream the three expected files to fixed destinations. Never let ZIP
// entries choose paths, create symlinks, or supply executable permissions.
static BOOL ExtractMember(NSURL *zip, NSString *member, NSURL *destination) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/unzip"];
    task.arguments = @[@"-p", zip.path, [@"Macindows.app/Contents/" stringByAppendingString:member]];
    task.environment = @{};
    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.standardInput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:NULL]) return NO;
    NSMutableData *bytes = [NSMutableData data];
    while (YES) {
        NSData *chunk = [pipe.fileHandleForReading readDataOfLength:65536];
        if (!chunk.length) break;
        if (bytes.length + chunk.length > UpdateLimit) {
            [pipe.fileHandleForReading closeFile];
            [task waitUntilExit];
            return NO;
        }
        [bytes appendData:chunk];
    }
    [task waitUntilExit];
    return task.terminationStatus == 0 && bytes.length &&
        [bytes writeToURL:destination options:NSDataWritingWithoutOverwriting error:NULL];
}

static NSData *VerifiedSigner(NSURL *bundle) {
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)bundle, kSecCSDefaultFlags, &code)) return nil;
    CFDictionaryRef info = NULL;
    if (SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckAllArchitectures, NULL) == errSecSuccess)
        SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    CFRelease(code);
    NSDictionary *details = CFBridgingRelease(info);
    NSArray *certs = details[(__bridge NSString *)kSecCodeInfoCertificates];
    if (!certs.count) return nil;
    return CFBridgingRelease(SecCertificateCopyData((__bridge SecCertificateRef)certs.firstObject));
}

static NSString *StageUpdate(NSURL *zip, NSDictionary *asset, NSString *version, NSURL *current, NSURL *candidate) {
    if (!MatchesDownload(zip, asset)) return @"The downloaded ZIP didn’t match GitHub’s checksum.";
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *contents = [candidate URLByAppendingPathComponent:@"Contents"];
    for (NSString *member in @[@"Info.plist", @"MacOS/Macindows", @"_CodeSignature/CodeResources"]) {
        NSURL *to = [contents URLByAppendingPathComponent:member];
        if (![fm createDirectoryAtURL:to.URLByDeletingLastPathComponent withIntermediateDirectories:YES
                           attributes:nil error:NULL] || !ExtractMember(zip, member, to))
            return @"Couldn’t unpack the release. Check free space and try again.";
    }
    NSURL *binary = [contents URLByAppendingPathComponent:@"MacOS/Macindows"];
    if (chmod(binary.fileSystemRepresentation, 0755)) return @"Couldn’t prepare the application executable.";
    NSData *signer = VerifiedSigner(current);
    if (!signer || ![signer isEqual:VerifiedSigner(candidate)])
        return @"The update must have a valid signature from the same signing certificate as this app.";
    NSDictionary *plist = [NSDictionary dictionaryWithContentsOfURL:[contents URLByAppendingPathComponent:@"Info.plist"] error:NULL];
    if (![plist[@"CFBundleIdentifier"] isEqual:NSBundle.mainBundle.bundleIdentifier] ||
        ![plist[@"CFBundleExecutable"] isEqual:@"Macindows"] ||
        ![plist[@"CFBundleShortVersionString"] isEqual:version])
        return @"The downloaded app doesn’t match this release or bundle identifier.";
    return nil;
}

// Both directories are on the same volume. A failed exchange leaves the
// existing app intact. A second exchange restores it if launch fails.
static BOOL ExchangeApps(NSURL *current, NSURL *candidate) {
    return renamex_np(current.fileSystemRepresentation, candidate.fileSystemRepresentation, RENAME_SWAP) == 0;
}
