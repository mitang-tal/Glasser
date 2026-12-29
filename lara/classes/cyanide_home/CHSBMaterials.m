//
//  sb_materials.m
//  Cyanide
//
//  See sb_materials.h. How CoreMaterial finds a recipe (iOS 18):
//  _SharedMaterialSettingsForRecipeWithNameFromBundle looks the name up in a
//  private cache (static NSMutableDictionary, name -> MTRecipeMaterialSettings)
//  and only on a miss loads <name>.materialrecipe: from the bundle the view
//  passed, then the override folder, then CoreMaterial's own bundle. So:
//   - our recipes go into an override folder in SpringBoard's temp directory;
//   - their names are removed from the cache and loaded again through a layer
//     that passes no bundle, which finds ours -- now every later request gets
//     them from the cache, even from views that name their own bundle
//     (folders: SpringBoardHome);
//   - views that already exist (the dock) load the recipe again, and their
//     weighting is set to 1: a layer blends its previous settings (weighting
//     0) into the new ones (1), and only the material view animates that.
//
//  The cache has no API. The shared cache is mapped at the same address in
//  every process, so its static variable is found here, in Cyanide: load a
//  recipe once and look through CoreMaterial's data for the dictionary that
//  now holds it. The same address in SpringBoard holds SpringBoard's cache.
//

#import "CHome.h"
#import "CHInternal.h"
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <malloc/malloc.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <ptrauth.h>

extern const uintptr_t objc_debug_isa_class_mask;

static NSString * const kSBMatCoreMaterialPath = @"/System/Library/PrivateFrameworks/CoreMaterial.framework/CoreMaterial";

#pragma mark - Local (in Cyanide)

static BOOL ch_sbmat_load_corematerial(void)
{
    static BOOL loaded;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        loaded = dlopen(kSBMatCoreMaterialPath.fileSystemRepresentation, RTLD_NOW) != NULL &&
                 objc_getClass("MTMaterialLayer") != Nil;
        if (!loaded) ch_logf("[SBMAT] CoreMaterial couldn't be loaded: %s\n", dlerror() ?: "MTMaterialLayer missing");
    });
    return loaded;
}

// The system's <name>.materialrecipe: CoreMaterial's own bundle, or the
// framework that ships it (SpringBoard's recipes live with SpringBoard).
static NSURL *ch_sbmat_system_recipe_url(NSString *name)
{
    for (NSString *framework in @[ @"SpringBoardHome", @"SpringBoard", @"SpringBoardFoundation", @"PlatterKit",
                                   @"ControlCenterUI", @"ControlCenterUIKit", @"CoverSheet" ]) {
        NSString *path = [NSString stringWithFormat:@"/System/Library/PrivateFrameworks/%@.framework/%@.materialrecipe",
                          framework, name];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) return [NSURL fileURLWithPath:path];
    }
    if (!ch_sbmat_load_corematerial()) return nil;
    SEL bundleSel = sel_registerName("coreMaterialRecipeBundle"), urlSel = sel_registerName("URLForMaterialRecipe:");
    if (![NSBundle respondsToSelector:bundleSel]) return nil;
    NSBundle *bundle = ((id (*)(id, SEL))objc_msgSend)(NSBundle.class, bundleSel);
    if (![bundle respondsToSelector:urlSel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(bundle, urlSel, name);
}

// The system's <name>.descendantrecipe (an ancestor recipe plus changes,
// e.g. Control Center's modulesSheer), as a dictionary, or nil.
static NSDictionary *ch_sbmat_system_descendant(NSString *name)
{
    NSURL *url = nil;
    for (NSString *framework in @[ @"CoreMaterial", @"SpringBoardHome", @"SpringBoard", @"ControlCenterUI", @"ControlCenterUIKit" ]) {
        NSString *path = [NSString stringWithFormat:@"/System/Library/PrivateFrameworks/%@.framework/%@.descendantrecipe",
                          framework, name];
        if ([NSFileManager.defaultManager fileExistsAtPath:path]) { url = [NSURL fileURLWithPath:path]; break; }
    }
    if (!url && ch_sbmat_load_corematerial()) {
        SEL bundleSel = sel_registerName("coreMaterialRecipeBundle"), urlSel = sel_registerName("URLForMaterialRecipeDescendant:");
        NSBundle *bundle = [NSBundle respondsToSelector:bundleSel] ? ((id (*)(id, SEL))objc_msgSend)(NSBundle.class, bundleSel) : nil;
        if ([bundle respondsToSelector:urlSel]) url = ((id (*)(id, SEL, id))objc_msgSend)(bundle, urlSel, name);
    }
    NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
    NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    return [plist isKindOfClass:NSDictionary.class] ? plist : nil;
}

// Address of CoreMaterial's recipe cache variable (the same in every
// process), found by loading `probe` here and looking for the dictionary
// holding it. 0 when not found.
static uint64_t ch_sbmat_cache_slot(NSString *probe)
{
    static uint64_t slot;
    if (slot) return slot;
    if (!ch_sbmat_load_corematerial()) return 0;
    id layer = [objc_getClass("MTMaterialLayer") new];
    ((void (*)(id, SEL, id))objc_msgSend)(layer, sel_registerName("setRecipeName:"), probe);

    const struct mach_header_64 *mh = NULL;
    intptr_t slide = 0;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strcmp(name, kSBMatCoreMaterialPath.fileSystemRepresentation) == 0) {
            mh = (const struct mach_header_64 *)_dyld_get_image_header(i);
            slide = _dyld_get_image_vmaddr_slide(i);
            break;
        }
    }
    if (!mh) { ch_logf("[SBMAT] CoreMaterial image not found\n"); return 0; }

    // What the cache can be: +[NSMutableDictionary new] or a CF dictionary.
    CFMutableDictionaryRef cf = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    uintptr_t dictClasses[2] = { (uintptr_t)object_getClass([NSMutableDictionary new]), (uintptr_t)object_getClass((__bridge id)cf) };
    CFRelease(cf);
    Class settingsCls = objc_getClass("MTRecipeMaterialSettings");

    const uint8_t *p = (const uint8_t *)(mh + 1);
    for (uint32_t c = 0; c < mh->ncmds && !slot; c++) {
        const struct load_command *lc = (const void *)p;
        p += lc->cmdsize;
        if (lc->cmd != LC_SEGMENT_64) continue;
        const struct segment_command_64 *seg = (const void *)lc;
        if (strncmp(seg->segname, "__DATA", 6) != 0) continue;   // __DATA, __DATA_DIRTY (statics)
        const struct section_64 *sect = (const void *)(seg + 1);
        for (uint32_t s = 0; s < seg->nsects && !slot; s++) {
            const uintptr_t *w = (const uintptr_t *)(uintptr_t)(sect[s].addr + slide);
            uint64_t words = sect[s].size / sizeof(uintptr_t);
            for (uint64_t k = 0; k < words; k++) {
                uintptr_t v = w[k];
                // Only heap blocks are dereferenced, and only their isa read,
                // until the class is known to be a dictionary.
                if (!v || (v & 0xf) || !malloc_zone_from_ptr((const void *)v)) continue;
                uintptr_t cls = (uintptr_t)ptrauth_strip((void *)(*(const uintptr_t *)v & objc_debug_isa_class_mask),
                                                         ptrauth_key_asda);
                if (cls != dictClasses[0] && cls != dictClasses[1]) continue;
                id value = ((__bridge NSDictionary *)(void *)v)[probe];
                if (value && (!settingsCls || [value isKindOfClass:settingsCls])) {
                    slot = (uint64_t)(uintptr_t)&w[k];
                    break;
                }
            }
        }
    }
    ch_logf("[SBMAT] recipe cache variable: %s (0x%llx)\n", slot ? "found" : "not found", slot);
    (void)layer;
    return slot;
}

// CoreMaterial asserts (and SpringBoard aborts) on a color component outside
// 0…1; the color picker hands out extended sRGB (P3 colors go past it).
static double ch_sbmat_unit(NSArray<NSNumber *> *rgba, NSUInteger i, double fallback)
{
    double v = i < rgba.count && [rgba[i] isKindOfClass:NSNumber.class] ? rgba[i].doubleValue : fallback;
    return isfinite(v) ? MIN(MAX(v, 0.0), 1.0) : fallback;
}

// Apple's recipe edited for `mode`. Version-2 recipes keep the backdrop
// filter in baseMaterial.materialFiltering and a tint next to it in
// baseMaterial.tinting; materialSettingsVersion stays (it names the format).
//  - Disabled: no blur and no tint, an identity, so CoreMaterial switches the
//    backdrop off.
//  - Color: the blur radius, and the tint as part of the filter (a color
//    matrix: each channel becomes (1 - a) * itself + a * color), which is
//    drawn with the material's rounding everywhere -- or, plainTint, as a
//    plain tint (Control Center's background: with the color matrix its
//    fade made dismissing Control Center slow).
//  - Visible: Apple's filter.
// On the lock screen, iOS draws notifications as one shared blur cut into
// rounded shapes; one with a changed material drops out of it and is drawn
// square (lara's recipe files do the same). nil when the system has no such
// recipe.
static NSData *ch_sbmat_edited_recipe(NSString *name, CHSBMatMode mode, NSArray<NSNumber *> *rgba, double blur,
                                   bool plainTint)
{
    NSURL *url = ch_sbmat_system_recipe_url(name);
    NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
    NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
    if (![plist isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *changed = [plist mutableCopy];
    NSMutableDictionary *base = [plist[@"baseMaterial"] isKindOfClass:NSDictionary.class] ? [plist[@"baseMaterial"] mutableCopy]
                                                                                       : [NSMutableDictionary dictionary];
    if (mode == CHSBMatModeDisabled) {
        base[@"materialFiltering"] = @{ @"blurRadius": @0 };
        [base removeObjectForKey:@"tinting"];
    } else if (mode == CHSBMatModeColor) {
        NSMutableDictionary *filtering = [base[@"materialFiltering"] isKindOfClass:NSDictionary.class]
            ? [base[@"materialFiltering"] mutableCopy] : [NSMutableDictionary dictionary];
        filtering[@"blurRadius"] = @(isfinite(blur) ? MIN(MAX(blur, 0), 100) : 0);
        double r = ch_sbmat_unit(rgba, 0, 0), g = ch_sbmat_unit(rgba, 1, 0), b = ch_sbmat_unit(rgba, 2, 0), a = ch_sbmat_unit(rgba, 3, 0.5);
        double k = 1.0 - a;
        if (plainTint) {
            base[@"materialFiltering"] = filtering;
            base[@"tinting"] = @{ @"tintAlpha": @(a),
                                  @"tintColor": @{ @"alpha": @1.0, @"red": @(r), @"green": @(g), @"blue": @(b) } };
        } else {
            filtering[@"colorMatrix"] = @{
                @"m11": @(k), @"m12": @0, @"m13": @0, @"m14": @0, @"m15": @(a * r),
                @"m21": @0, @"m22": @(k), @"m23": @0, @"m24": @0, @"m25": @(a * g),
                @"m31": @0, @"m32": @0, @"m33": @(k), @"m34": @0, @"m35": @(a * b),
                @"m41": @0, @"m42": @0, @"m43": @0, @"m44": @1, @"m45": @0 };
            base[@"materialFiltering"] = filtering;
            [base removeObjectForKey:@"tinting"];
        }
    }
    changed[@"baseMaterial"] = base;
    return [NSPropertyListSerialization dataWithPropertyList:changed format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
}

#pragma mark - SpringBoard

static void ch_sbmat_cfrelease(uint64_t cf)
{
    if (cf) r_dlsym_call(R_TIMEOUT, "CFRelease", cf, 0, 0, 0, 0, 0, 0, 0);
}

// Writes `files` (name -> data) into a new folder in SpringBoard's temp
// directory and returns its path (a remote NSString, retained), or 0. A new
// folder each time: NSBundle caches a folder's contents.
static uint64_t ch_sbmat_write_folder(NSDictionary<NSString *, NSData *> *files)
{
    uint64_t tmp = r_dlsym_call(R_TIMEOUT, "NSTemporaryDirectory", 0, 0, 0, 0, 0, 0, 0, 0);
    if (!r_is_objc_ptr(tmp)) return 0;
    NSString *leaf = [@"LaraCHMaterials-" stringByAppendingString:[NSUUID.UUID.UUIDString substringToIndex:8]];
    uint64_t leafStr = r_cfstr(leaf.UTF8String);
    uint64_t dir = r_msg2(tmp, "stringByAppendingPathComponent:", leafStr, 0, 0, 0);
    ch_sbmat_cfrelease(leafStr);
    if (!r_is_objc_ptr(dir)) return 0;
    r_msg2(dir, "retain", 0, 0, 0, 0);
    uint64_t fm = r_msg2(r_class("NSFileManager"), "defaultManager", 0, 0, 0, 0);
    if (!r_msg2(fm, "createDirectoryAtPath:withIntermediateDirectories:attributes:error:", dir, 1, 0, 0)) {
        ch_logf("[SBMAT] SpringBoard couldn't create its recipe folder\n");
        r_release(dir);
        return 0;
    }
    __block BOOL ok = YES;
    [files enumerateKeysAndObjectsUsingBlock:^(NSString *file, NSData *data, BOOL *stop) {
        ch_logf("[SBMAT] writing %s (%lu bytes)...\n", file.UTF8String, (unsigned long)data.length);
        uint64_t buf = r_dlsym_call(R_TIMEOUT, "malloc", data.length, 0, 0, 0, 0, 0, 0, 0);
        uint64_t name = r_cfstr(file.UTF8String);
        uint64_t path = name ? r_msg2(dir, "stringByAppendingPathComponent:", name, 0, 0, 0) : 0;
        uint64_t nsdata = (buf && ch_remote_write(buf, data.bytes, data.length))
            ? r_msg2(r_class("NSData"), "dataWithBytes:length:", buf, data.length, 0, 0) : 0;
        BOOL wrote = r_is_objc_ptr(nsdata) && r_is_objc_ptr(path) && r_msg2(nsdata, "writeToFile:atomically:", path, 1, 0, 0);
        if (buf) r_free(buf);
        ch_sbmat_cfrelease(name);
        ch_logf("[SBMAT] wrote %s (%lu bytes): %s\n", file.UTF8String, (unsigned long)data.length, wrote ? "ok" : "failed");
        if (!wrote) { ok = NO; *stop = YES; }
    }];
    if (!ok) { r_release(dir); return 0; }
    return dir;
}

static NSString *ch_sbmat_recipe_name(uint64_t layer)
{
    uint64_t rn = r_is_objc_ptr(layer) && r_responds_main(layer, "recipeName")
        ? r_msg2_main(layer, "recipeName", 0, 0, 0, 0) : 0;
    char buf[128] = {0};
    return r_is_objc_ptr(rn) && r_read_nsstring(rn, buf, sizeof(buf)) ? @(buf) : nil;
}

// The Home Screen's root folder view (pages and dock). 0 when not found.
static uint64_t ch_sbmat_root_folder_view(void)
{
    uint64_t ctrl = r_msg2_main(r_class("SBIconController"), "sharedInstance", 0, 0, 0, 0);
    uint64_t mgr = r_is_objc_ptr(ctrl) ? r_msg2_main(ctrl, "iconManager", 0, 0, 0, 0) : 0;
    uint64_t root = r_is_objc_ptr(mgr) ? r_msg2_main(mgr, "rootFolderController", 0, 0, 0, 0) : 0;
    return r_is_objc_ptr(root) ? r_msg2_main(root, "rootFolderView", 0, 0, 0, 0) : 0;
}

// The dock's material view, straight from the home screen's view
// controllers (a view walk is too slow). 0 when not found.
static uint64_t ch_sbmat_dock_material_view(void)
{
    uint64_t rootView = ch_sbmat_root_folder_view();
    uint64_t dock = r_is_objc_ptr(rootView) && r_responds_main(rootView, "dockView")
        ? r_msg2_main(rootView, "dockView", 0, 0, 0, 0) : 0;
    uint64_t bg = r_is_objc_ptr(dock) && r_responds_main(dock, "backgroundView")
        ? r_msg2_main(dock, "backgroundView", 0, 0, 0, 0) : 0;
    return r_is_objc_ptr(bg) && r_msg2_main(bg, "isKindOfClass:", r_class("MTMaterialView"), 0, 0, 0) ? bg : 0;
}

// Recipes of items set to Disabled, during an apply.
static NSSet<NSString *> *g_ch_sbmat_disabled;

// CoreMaterial's recipe cache in SpringBoard (name -> MTRecipeMaterialSettings)
// as found for this apply, so a layer's current settings can be compared with
// what the cache holds for its recipe now.
static uint64_t g_ch_sbmat_recipe_cache;

// Recipe names that resolved in the cache while this apply loaded its files
// through the probe layer (plain recipes first). One of them, different from
// the layer's own recipe, is used as the temporary "bounce" name when a layer
// keeps its previous settings object for an unchanged recipe name.
static NSMutableArray<NSString *> *g_ch_sbmat_loaded;

// Material views already reloaded during this apply (a view can be reached by
// several walks: App Library, Home Screen, whole windows). Reset per apply.
static uint64_t g_ch_sbmat_reloaded_views[64];
static NSString *g_ch_sbmat_reloaded_recipes[64];
static int g_ch_sbmat_reloaded_view_count;

static void ch_sbmat_reload_begin(void)
{
    for (int i = 0; i < g_ch_sbmat_reloaded_view_count; i++) g_ch_sbmat_reloaded_recipes[i] = nil;
    g_ch_sbmat_reloaded_view_count = 0;
    g_ch_sbmat_loaded = [NSMutableArray array];
    g_ch_sbmat_recipe_cache = 0;
}

static int ch_sbmat_reloaded_view_index(uint64_t view)
{
    for (int i = 0; i < g_ch_sbmat_reloaded_view_count; i++)
        if (g_ch_sbmat_reloaded_views[i] == view) return i;
    return -1;
}

static void ch_sbmat_note_reloaded_view(uint64_t view, NSString *recipe)
{
    if (g_ch_sbmat_reloaded_view_count >= 64) return;
    g_ch_sbmat_reloaded_views[g_ch_sbmat_reloaded_view_count] = view;
    g_ch_sbmat_reloaded_recipes[g_ch_sbmat_reloaded_view_count] = recipe;
    g_ch_sbmat_reloaded_view_count++;
}

static void ch_sbmat_note_loaded(NSString *recipe)
{
    if (recipe.length && ![g_ch_sbmat_loaded containsObject:recipe]) [g_ch_sbmat_loaded addObject:recipe];
}

// A recipe name loaded into the cache this apply that is not `recipe`: plain
// recipes first, the laraext- ancestors only if nothing else is left.
static NSString *ch_sbmat_bounce_name_for(NSString *recipe)
{
    for (NSString *name in g_ch_sbmat_loaded)
        if (![name isEqualToString:recipe] && ![name hasPrefix:@"laraext-"]) return name;
    for (NSString *name in g_ch_sbmat_loaded)
        if (![name isEqualToString:recipe]) return name;
    return nil;
}

static uint64_t ch_sbmat_cached_settings(NSString *recipe)
{
    if (!r_is_objc_ptr(g_ch_sbmat_recipe_cache) || recipe.length == 0) return 0;
    uint64_t key = r_cfstr(recipe.UTF8String);
    if (!key) return 0;
    uint64_t value = r_msg2_main(g_ch_sbmat_recipe_cache, "objectForKey:", key, 0, 0, 0);
    ch_sbmat_cfrelease(key);
    return value;
}

static uint64_t ch_sbmat_layer_settings(uint64_t layer)
{
    return r_is_objc_ptr(layer) && r_responds_main(layer, "_recipeSettings")
        ? r_msg2_main(layer, "_recipeSettings", 0, 0, 0, 0) : 0;
}

// Read-only: the CAFilter names currently on the layer's `filters` (e.g.
// gaussianBlur, variableBlur, colorMatrix) and whether any of them is a blur,
// so the log shows what the reload actually put on the layer. Only the
// filter's -name is read (no KVC, no filter values touched).
static NSString *ch_sbmat_filter_summary(uint64_t layer, bool *outHasBlur)
{
    if (outHasBlur) *outHasBlur = false;
    if (!r_is_objc_ptr(layer) || !r_responds_main(layer, "filters")) return @"-";
    uint64_t arr = r_msg2_main_retained(layer, "filters");
    if (!r_is_objc_ptr(arr)) return @"none";
    uint64_t items[16];
    int n = r_array_items_of_class(arr, 0, items, 16);
    r_release(arr);
    if (n <= 0) return @"none";
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        char name[64] = {0};
        uint64_t nm = r_responds_main(items[i], "name") ? r_msg2_main(items[i], "name", 0, 0, 0, 0) : 0;
        if (r_is_objc_ptr(nm)) r_read_nsstring(nm, name, sizeof(name));
        [labels addObject:name[0] ? @(name) : @"?"];
        if (outHasBlur && name[0] && strstr(name, "lur")) *outHasBlur = true;
    }
    return [labels componentsJoinedByString:@","];
}

// Makes an existing material view load its recipe again (from the cache,
// which now holds ours or Apple's) and show it fully. Disabled: an existing
// layer keeps its old filters when the new settings are an identity
// (CoreMaterial's preservingFiltersIfIdentity), so its blur would stay. Hiding
// the view isn't enough on its own -- SpringBoard shows recycled folder icons
// again while paging, old blur and all -- so the old filters are removed and
// the backdrop switched off too; nothing is left to draw.
// setWeighting: false for views whose owner animates the weighting itself
// (Control Center on every open and dismiss): forcing it there left the
// background behind for a moment when dismissing.
static bool ch_sbmat_reload_view(uint64_t view, bool setWeighting)
{
    if (!r_is_objc_ptr(view)) return false;
    // Each view is reloaded once per apply: the App Library lookup, the Home
    // Screen walk and the whole-window walk all reach the same views.
    if (ch_sbmat_reloaded_view_index(view) >= 0) return false;
    uint64_t layer = r_msg2_main(view, "layer", 0, 0, 0, 0);
    NSString *recipe = r_is_objc_ptr(layer) && r_responds_main(layer, "setRecipeName:") ? ch_sbmat_recipe_name(layer) : nil;
    if (!recipe) return false;
    ch_sbmat_note_reloaded_view(view, recipe);
    uint64_t str = r_cfstr(recipe.UTF8String);
    uint64_t before = ch_sbmat_layer_settings(layer);
    uint64_t cached = ch_sbmat_cached_settings(recipe);
    r_msg2_main(layer, "setRecipeName:", str, 0, 0, 0);
    uint64_t after = ch_sbmat_layer_settings(layer);
    bool forced = false;
    // On iOS 27 a layer whose recipe name did not change can hand back the very
    // same settings object (seen for knowledgeBackground: before == after),
    // so a pointer compare alone cannot tell whether it resolved the recipe
    // again. When the layer is not already on the object the cache now holds
    // for this recipe, switch its name to another recipe that loaded into the
    // cache this apply and straight back: the name really changes, so the
    // lookup runs again and the layer ends on the cache's current settings.
    if (after == before && before != cached) {
        NSString *bounceName = ch_sbmat_bounce_name_for(recipe);
        uint64_t bounce = bounceName ? r_cfstr(bounceName.UTF8String) : 0;
        if (bounce) {
            r_msg2_main(layer, "setRecipeName:", bounce, 0, 0, 0);
            uint64_t mid = ch_sbmat_layer_settings(layer);
            r_msg2_main(layer, "setRecipeName:", str, 0, 0, 0);
            ch_sbmat_cfrelease(bounce);
            after = ch_sbmat_layer_settings(layer);
            forced = true;
            ch_logf("[SBMAT] %s: recipe switch via %s to force lookup (settings 0x%llx -> 0x%llx -> 0x%llx, cache 0x%llx)\n",
                    recipe.UTF8String, bounceName.UTF8String, before, mid, after, cached);
        }
    }
    ch_sbmat_cfrelease(str);
    bool disabled = [g_ch_sbmat_disabled containsObject:recipe];
    // Back on before reconfiguring, in case an earlier Disabled switched it off.
    if (!disabled && r_responds_main(layer, "setEnabled:")) r_msg2_main(layer, "setEnabled:", 1, 0, 0, 0);
    if (r_responds_main(layer, "_updateForChangeInRecipeAndConfiguration"))
        r_msg2_main(layer, "_updateForChangeInRecipeAndConfiguration", 0, 0, 0, 0);
    // Weighting 0 shows the previous settings, 1 the new ones; the material
    // view manages it, the layer follows.
    double one = 1.0;
    if (setWeighting && r_responds_main(view, "setWeighting:"))
        r_msg2_main_raw(view, "setWeighting:", &one, sizeof(one), NULL, 0, NULL, 0, NULL, 0);
    if (setWeighting && r_responds_main(layer, "setWeighting:"))
        r_msg2_main_raw(layer, "setWeighting:", &one, sizeof(one), NULL, 0, NULL, 0, NULL, 0);
    // The filters are rebuilt in -layoutSublayers only while _needsConfiguring is set.
    if (r_responds_main(layer, "_setNeedsConfiguring"))
        r_msg2_main(layer, "_setNeedsConfiguring", 0, 0, 0, 0);
    r_msg2_main(layer, "layoutIfNeeded", 0, 0, 0, 0);
    if (disabled) {
        r_msg2_main(layer, "setFilters:", 0, 0, 0, 0);
        if (r_responds_main(layer, "setEnabled:")) r_msg2_main(layer, "setEnabled:", 0, 0, 0, 0);
        r_msg2_main(layer, "setBackgroundColor:", 0, 0, 0, 0);
    }
    r_msg2_main(view, "setHidden:", disabled, 0, 0, 0);
    bool changed = before != after;
    bool current = before != 0 && before == cached;
    bool hasBlur = false;
    NSString *filters = ch_sbmat_filter_summary(layer, &hasBlur);
    const char *state = changed ? "new settings" : current ? "already current" : "same settings";
    ch_logf("[SBMAT] %s reloaded (%s%s; settings 0x%llx -> 0x%llx, cache 0x%llx; filters=[%s] blur=%s)%s\n",
            recipe.UTF8String, state, forced ? ", forced" : "", before, after, cached,
            filters.UTF8String, hasBlur ? "yes" : "no",
            disabled ? ", backdrop off and hidden (Disabled)" : "");
    return changed || current;
}

static NSString *ch_sbmat_histogram_string(NSCountedSet *seen)
{
    NSMutableArray<NSString *> *list = [NSMutableArray array];
    for (NSString *r in seen) [list addObject:[NSString stringWithFormat:@"%@x%lu", r, (unsigned long)[seen countForObject:r]]];
    return [list componentsJoinedByString:@", "];
}

// The actual walk: every MTMaterialView under `root` (ch_collect_views_main's
// 4096-visit / 256-view caps apply), the managed ones reloaded, filling
// `outTotal` and `histogram` when given. No logging.
static int ch_sbmat_reload_materials_under(uint64_t root, NSSet<NSString *> *names, bool setWeighting,
                                           int *outTotal, NSCountedSet *histogram)
{
    if (!r_is_objc_ptr(root)) return 0;
    static uint64_t views[256];
    int n = ch_collect_views_main(root, r_class("MTMaterialView"), views, 256);
    int reloaded = 0;
    for (int i = 0; i < n; i++) {
        int done = ch_sbmat_reloaded_view_index(views[i]);
        if (done >= 0) {
            if (histogram) [histogram addObject:g_ch_sbmat_reloaded_recipes[done] ?: @"?"];
            continue;
        }
        uint64_t layer = r_msg2_main(views[i], "layer", 0, 0, 0, 0);
        NSString *recipe = ch_sbmat_recipe_name(layer);
        if (histogram) [histogram addObject:recipe ?: @"?"];
        if (recipe && [names containsObject:recipe] && ch_sbmat_reload_view(views[i], setWeighting)) reloaded++;
    }
    if (outTotal) *outTotal = n;
    return reloaded;
}

// Existing material views under `root` whose recipe is one of `names`,
// reloaded (main-thread walk: only for small subtrees).
static int ch_sbmat_reload_views_under(uint64_t root, NSSet<NSString *> *names, const char *what, bool setWeighting)
{
    if (!r_is_objc_ptr(root)) { ch_logf("[SBMAT] %s: not loaded, nothing to reload\n", what); return 0; }
    NSCountedSet *seen = [NSCountedSet set];
    int n = 0;
    int reloaded = ch_sbmat_reload_materials_under(root, names, setWeighting, &n, seen);
    ch_logf("[SBMAT] %s: %d material view(s) [%s], %d reloaded\n", what, n,
           ch_sbmat_histogram_string(seen).UTF8String, reloaded);
    return reloaded;
}

// Every window SpringBoard owns: UIApplication.sharedApplication.windows
// (still answering on iOS 27), else the connected scenes' windows. Capped.
static int ch_sbmat_collect_windows(uint64_t *out, int cap)
{
    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app)) return 0;
    uint64_t windowCls = r_class("UIWindow");
    int n = 0;
    uint64_t wins = r_responds_main(app, "windows") ? r_msg2_main_retained(app, "windows") : 0;
    if (r_is_objc_ptr(wins)) {
        n = r_array_items_of_class(wins, windowCls, out, cap);
        if (!n) n = r_array_items_of_class(wins, 0, out, cap);
        r_release(wins);
    }
    if (n > 0) return n;
    // Fallback: connectedScenes -> each scene's windows.
    if (!r_responds_main(app, "connectedScenes")) return 0;
    uint64_t scenes = r_msg2_main_retained(app, "connectedScenes");
    if (!r_is_objc_ptr(scenes)) return 0;
    uint64_t arr = r_msg2_main_retained(scenes, "allObjects");
    if (r_is_objc_ptr(arr)) {
        uint64_t items[16];
        int ns = r_array_items_of_class(arr, 0, items, 16);
        for (int i = 0; i < ns && n < cap; i++) {
            if (!r_responds_main(items[i], "windows")) continue;
            uint64_t sw = r_msg2_main_retained(items[i], "windows");
            if (!r_is_objc_ptr(sw)) continue;
            int k = r_array_items_of_class(sw, windowCls, out + n, cap - n);
            if (!k) k = r_array_items_of_class(sw, 0, out + n, cap - n);
            n += k;
            r_release(sw);
        }
        r_release(arr);
    }
    r_release(scenes);
    return n;
}

// Reloads managed material views in every window, not only under the Home
// Screen's root folder view: SpringBoard keeps material views of its own in
// other window subtrees too (Spotlight / Today view / App Library search
// backdrops among them), and those never showed up in the root folder view
// walk. One walk per window (ch_collect_views_main's own caps apply per
// call); views already reloaded earlier in this apply are skipped by
// ch_sbmat_reload_view. Weighting stays with the owner (false --
// SBSearchBackdropView drives its own weighting from its transition
// progress).
static void ch_sbmat_reload_all_windows(NSSet<NSString *> *names)
{
    uint64_t windows[48];
    int nWindows = ch_sbmat_collect_windows(windows, 48);
    if (nWindows <= 0) { ch_logf("[SBMAT] Windows: none found, skipped\n"); return; }
    int total = 0, reloaded = 0;
    NSCountedSet *hist = [NSCountedSet set];
    for (int i = 0; i < nWindows; i++) {
        int wTotal = 0;
        NSCountedSet *wHist = [NSCountedSet set];
        int k = ch_sbmat_reload_materials_under(windows[i], names, false, &wTotal, wHist);
        for (NSString *r in wHist) {
            NSUInteger c = [wHist countForObject:r];
            for (NSUInteger j = 0; j < c; j++) [hist addObject:r];
        }
        total += wTotal;
        reloaded += k;
        if (wTotal > 0)
            ch_logf("[SBMAT] Window %d: %d material view(s) [%s], %d reloaded\n", i, wTotal,
                    ch_sbmat_histogram_string(wHist).UTF8String, k);
    }
    ch_logf("[SBMAT] Windows: %d window(s), %d material view(s) [%s], %d reloaded\n", nWindows, total,
            ch_sbmat_histogram_string(hist).UTF8String, reloaded);
}

// Folder icons on the Home Screen and in the dock each have a material view
// of their own (SBFolderIconImageView._backgroundView), kept as long as the
// icon is: without a reload they keep whatever they were last built with.
static void ch_sbmat_reload_folder_icons(NSSet<NSString *> *names)
{
    uint64_t rootView = ch_sbmat_root_folder_view();
    if (!r_is_objc_ptr(rootView)) { ch_logf("[SBMAT] folder icons: Home Screen not found\n"); return; }
    uint64_t lists[48];
    int nLists = 0;
    uint64_t pages = r_responds_main(rootView, "iconListViews") ? r_msg2_main_retained(rootView, "iconListViews") : 0;
    if (r_is_objc_ptr(pages)) {
        nLists = r_array_items_of_class(pages, r_class("SBIconListView"), lists, 47);
        r_release(pages);
    }
    uint64_t dockList = r_responds_main(rootView, "dockListView") ? r_msg2_main(rootView, "dockListView", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(dockList)) lists[nLists++] = dockList;
    uint64_t iconViewCls = r_class("SBIconView"), folderImageCls = r_class("SBFolderIconImageView");
    uint64_t materialCls = r_class("MTMaterialView");
    static uint64_t icons[128];
    int folders = 0, reloaded = 0;
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (int l = 0; l < nLists; l++) {
        int n = ch_collect_views_main(lists[l], iconViewCls, icons, 128);
        for (int i = 0; i < n; i++) {
            uint64_t image = r_ivar_value(icons[i], "_iconImageView");
            if (!r_is_objc_ptr(image) || !r_msg2_main(image, "isKindOfClass:", folderImageCls, 0, 0, 0)) continue;
            folders++;
            uint64_t bg = r_ivar_value(image, "_backgroundView");
            if (!r_is_objc_ptr(bg) || !r_msg2_main(bg, "isKindOfClass:", materialCls, 0, 0, 0)) continue;
            NSString *recipe = ch_sbmat_recipe_name(r_msg2_main(bg, "layer", 0, 0, 0, 0));
            [seen addObject:recipe ?: @"?"];
            if (recipe && [names containsObject:recipe] && ch_sbmat_reload_view(bg, true)) reloaded++;
        }
    }
    ch_logf("[SBMAT] folder icons: %d page(s), %d folder(s) [%s], %d reloaded\n", nLists, folders,
           [seen.allObjects componentsJoinedByString:@", "].UTF8String, reloaded);
}

// Control Center keeps its views once it has been opened: reach them
// through its view controller, or else its window.
static void ch_sbmat_reload_control_center(NSSet<NSString *> *names)
{
    // iOS 18: one per window scene (the shared instance is nil).
    uint64_t app = r_msg2_main(r_class("UIApplication"), "sharedApplication", 0, 0, 0, 0);
    uint64_t manager = r_is_objc_ptr(app) && r_responds_main(app, "windowSceneManager") ? r_msg2_main(app, "windowSceneManager", 0, 0, 0, 0) : 0;
    uint64_t scene = r_is_objc_ptr(manager) && r_responds_main(manager, "embeddedDisplayWindowScene")
        ? r_msg2_main(manager, "embeddedDisplayWindowScene", 0, 0, 0, 0) : 0;
    uint64_t cc = r_is_objc_ptr(scene) && r_responds_main(scene, "controlCenterController")
        ? r_msg2_main(scene, "controlCenterController", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(cc)) cc = r_msg2_main(r_class("SBControlCenterController"), "sharedInstanceIfExists", 0, 0, 0, 0);
    uint64_t vc = r_is_objc_ptr(cc) && r_responds_main(cc, "viewController") ? r_msg2_main(cc, "viewController", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(vc) && r_is_objc_ptr(cc)) vc = r_ivar_value(cc, "_viewController");
    bool loaded = r_is_objc_ptr(vc) && r_msg2_main(vc, "isViewLoaded", 0, 0, 0, 0);
    uint64_t window = r_is_objc_ptr(cc) ? r_ivar_value(cc, "_window") : 0;
    ch_logf("[SBMAT] Control Center: controller=%d viewController=%d viewLoaded=%d window=%d\n",
           r_is_objc_ptr(cc), r_is_objc_ptr(vc), loaded, r_is_objc_ptr(window));
    int n = ch_sbmat_reload_views_under(loaded ? r_msg2_main(vc, "view", 0, 0, 0, 0) : 0, names, "Control Center view", false);
    if (!n && r_is_objc_ptr(window)) ch_sbmat_reload_views_under(window, names, "Control Center window", false);
}

// The blur behind the app switcher (and over the Home Screen): one
// long-lived SBHomeScreenBackdropView with its own material view and a
// blurred snapshot it reuses.
static void ch_sbmat_reload_home_backdrop(NSSet<NSString *> *names)
{
    uint64_t ui = r_msg2_main(r_class("SBUIController"), "sharedInstance", 0, 0, 0, 0);
    uint64_t backdrop = r_is_objc_ptr(ui) ? r_ivar_value(ui, "_homeScreenBackdropView") : 0;
    uint64_t material = r_is_objc_ptr(backdrop) ? r_ivar_value(backdrop, "_materialView") : 0;
    NSString *recipe = r_is_objc_ptr(material) ? ch_sbmat_recipe_name(r_msg2_main(material, "layer", 0, 0, 0, 0)) : nil;
    bool reloaded = recipe && [names containsObject:recipe] && ch_sbmat_reload_view(material, true);
    if (r_is_objc_ptr(backdrop) && r_responds_main(backdrop, "_invalidateBackdropSnapshot"))
        r_msg2_main(backdrop, "_invalidateBackdropSnapshot", 0, 0, 0, 0);
    ch_logf("[SBMAT] home screen backdrop: %s, material %s (%s)\n", r_is_objc_ptr(backdrop) ? "found" : "not found",
           reloaded ? "reloaded" : "not reloaded", (recipe ?: @"none yet").UTF8String);
}

// The App Library's full-screen backdrop (recipe
// coplanarLeadingTrailingBackgroundBlur, created by SBSearchBackdropView)
// is not met by the Home Screen's root folder view walk. SpringBoard keeps
// it with the App Library controller (SBIconController's iconManager ->
// overlayLibraryViewController) or with the root folder view's own
// search / trailing-custom backdrop views, so look at those directly and
// reload only material views whose recipe is one of `names` (no window-wide
// walk; small subtrees only). Weighting is left alone (false): the backdrop
// view drives its own weighting from its transition progress.
static void ch_sbmat_reload_app_library(NSSet<NSString *> *names)
{
    int reloaded = 0;
    uint64_t rootView = ch_sbmat_root_folder_view();

    // 1. The root folder view's own backdrop views: search pulldown and the
    //    trailing custom (App Library) page.
    if (r_is_objc_ptr(rootView)) {
        const char *ivars[2] = { "_searchBackdropView", "_trailingCustomBackdropView" };
        const char *props[2] = { "searchBackdropView", "trailingCustomBackdropView" };
        for (int i = 0; i < 2; i++) {
            uint64_t backdrop = r_ivar_value(rootView, ivars[i]);
            if (!r_is_objc_ptr(backdrop) && r_responds_main(rootView, props[i]))
                backdrop = r_msg2_main(rootView, props[i], 0, 0, 0, 0);
            uint64_t material = r_is_objc_ptr(backdrop) ? r_ivar_value(backdrop, "_materialView") : 0;
            if (!r_is_objc_ptr(material) && r_is_objc_ptr(backdrop) && r_responds_main(backdrop, "_materialView"))
                material = r_msg2_main(backdrop, "_materialView", 0, 0, 0, 0);
            NSString *recipe = r_is_objc_ptr(material)
                ? ch_sbmat_recipe_name(r_msg2_main(material, "layer", 0, 0, 0, 0)) : nil;
            bool managed = recipe && [names containsObject:recipe];
            bool ok = managed && ch_sbmat_reload_view(material, false);
            if (ok) reloaded++;
            ch_logf("[SBMAT] root backdrop %s: %s, material recipe %s, %s\n", ivars[i],
                    r_is_objc_ptr(backdrop) ? "found" : "none", (recipe ?: @"?").UTF8String,
                    !recipe ? "no material" : !managed ? "not managed" : ok ? "reloaded" : "not reloaded");
        }
    }

    // 2. The App Library controller's own view, when it has been loaded.
    uint64_t ctrl = r_msg2_main(r_class("SBIconController"), "sharedInstance", 0, 0, 0, 0);
    uint64_t mgr = r_is_objc_ptr(ctrl) && r_responds_main(ctrl, "iconManager")
        ? r_msg2_main(ctrl, "iconManager", 0, 0, 0, 0) : 0;
    uint64_t vc = 0;
    if (r_is_objc_ptr(mgr)) {
        if (r_responds_main(mgr, "overlayLibraryViewController"))
            vc = r_msg2_main(mgr, "overlayLibraryViewController", 0, 0, 0, 0);
        if (!r_is_objc_ptr(vc)) vc = r_ivar_value(mgr, "_overlayLibraryViewController");
    }
    bool loaded = r_is_objc_ptr(vc) && r_responds_main(vc, "isViewLoaded")
        ? (r_msg2_main(vc, "isViewLoaded", 0, 0, 0, 0) & 0xff) != 0 : false;
    uint64_t view = loaded ? r_msg2_main(vc, "view", 0, 0, 0, 0) : 0;
    ch_logf("[SBMAT] App Library: controller=%d viewLoaded=%d\n", r_is_objc_ptr(vc), loaded);
    if (r_is_objc_ptr(view)) {
        reloaded += ch_sbmat_reload_views_under(view, names, "App Library view", false);
    } else {
        ch_logf("[SBMAT] App Library view: not loaded, skipped (views created later load the new recipes)\n");
    }

    // 3. Last resort when nothing matched yet: the root folder view's siblings
    //    in its parent (a backdrop beside it rather than under it).
    if (!reloaded && r_is_objc_ptr(rootView)) {
        uint64_t parent = r_msg2_main(rootView, "superview", 0, 0, 0, 0);
        uint64_t subs = r_is_objc_ptr(parent) ? r_msg2_main_retained(parent, "subviews") : 0;
        if (r_is_objc_ptr(subs)) {
            uint64_t count = r_msg2_main(subs, "count", 0, 0, 0, 0);
            if (count > 64) count = 64;
            int checked = 0;
            for (uint64_t i = 0; i < count; i++) {
                uint64_t sub = r_msg2_main(subs, "objectAtIndex:", i, 0, 0, 0);
                if (!r_is_objc_ptr(sub) || sub == rootView) continue;
                checked++;
                reloaded += ch_sbmat_reload_views_under(sub, names, "Home Screen sibling", false);
            }
            r_release(subs);
            ch_logf("[SBMAT] Home Screen parent: %d sibling view(s) checked, %d reloaded\n", checked, reloaded);
        }
    }
    ch_logf("[SBMAT] App Library: %d reloaded in total\n", reloaded);
}

#pragma mark - Items and apply

NSString * const kCHSBMatConfigKey = @"CYSpringBoardToolsConfig";

static const CHSBMatItem kCHSBMatItems[] = {
    { "dock",         "Dock",                   "dock.rectangle",              "dockDark,dockLight", 30, false },
    { "folder",       "Folder Background",      "folder",                      "folderDark,folderLight,folderDarkSimplified,folderLightSimplified", 30, false },
    { "folderBlur",   "Folder Blur",            "folder.circle",               "folderExpandedBackgroundHome,folderExpandedBackgroundHomeSimplified,homeScreenOverlay", 9, false },
    { "ccModules",    "Control Center Modules", "switch.2",                    "modulesSheer", 15, false },
    { "ccBackground", "Control Center Blur",    "square.on.square",            "modulesBackground", 25, true },
    { "switcher",     "App Switcher Blur",      "apps.iphone",                 "homeScreenBackdrop-application", 20, false },
    { "notifications","Notification Banners",   "platter.filled.top.iphone",   "platters,plattersDark", 30, false },
    { NULL, NULL, NULL, NULL, 0, false },
};

const CHSBMatItem *ch_sbmat_items(void) { return kCHSBMatItems; }

static NSArray<NSString *> *ch_sbmat_item_recipes(const CHSBMatItem *item)
{
    return [@(item->recipes) componentsSeparatedByString:@","];
}

bool ch_sbmat_apply(NSDictionary<NSString *, NSDictionary *> *config, NSString **why)
{
    __autoreleasing NSString *dummy = nil;
    if (!why) why = &dummy;
    ch_sbmat_reload_begin();

    // Our recipes, and every name we manage (Visible ones get Apple's back).
    NSMutableArray<NSString *> *allNames = [NSMutableArray array];
    NSMutableSet<NSString *> *disabled = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSData *> *files = [NSMutableDictionary dictionary];
    for (const CHSBMatItem *item = kCHSBMatItems; item->key; item++) {
        NSDictionary *c = [config[@(item->key)] isKindOfClass:NSDictionary.class] ? config[@(item->key)] : nil;
        CHSBMatMode mode = (CHSBMatMode)[c[@"mode"] integerValue];
        NSArray *rgba = [c[@"color"] isKindOfClass:NSArray.class] ? c[@"color"] : nil;
        double blur = c[@"blur"] ? [c[@"blur"] doubleValue] : item->defaultBlur;
        ch_logf("[SBMAT] %s: %s%s\n", item->key, mode == CHSBMatModeColor ? "Color" : mode == CHSBMatModeDisabled ? "Disabled" : "Visible",
               mode == CHSBMatModeColor ? [[NSString stringWithFormat:@" blur=%.0f tint=%@", blur,
                                          [rgba componentsJoinedByString:@","] ?: @"default"] UTF8String] : "");

        if (mode == CHSBMatModeDisabled) [disabled addObjectsFromArray:ch_sbmat_item_recipes(item)];
        for (NSString *name in ch_sbmat_item_recipes(item)) {
            [allNames addObject:name];
            if (mode == CHSBMatModeVisible) continue;
            NSData *data = ch_sbmat_edited_recipe(name, mode, rgba, blur, item->plainTint);
            if (data) { files[[name stringByAppendingPathExtension:@"materialrecipe"]] = data; continue; }
            // A descendant recipe: ours points at an edited copy of its
            // ancestor (under our own name) and keeps Apple's changes --
            // for Control Center's modulesSheer those make 25 module blurs
            // cheap (backdropScale 0.05, low quality); without them
            // dismissing Control Center got slow. Only the blur radius is ours.
            NSDictionary *desc = ch_sbmat_system_descendant(name);
            NSString *ancestor = [desc[@"ancestorRecipe"] isKindOfClass:NSString.class] ? desc[@"ancestorRecipe"] : nil;
            NSData *base = ancestor ? ch_sbmat_edited_recipe(ancestor, mode, rgba, blur, item->plainTint) : nil;
            if (!base) { ch_logf("[SBMAT] %s: not on this iOS version, skipped\n", name.UTF8String); continue; }
            ch_logf("[SBMAT] %s: descendant of %s, original: %s\n", name.UTF8String, ancestor.UTF8String,
                   [[desc.description componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet] componentsJoinedByString:@" "].UTF8String);
            NSString *ours = [@"laraext-" stringByAppendingString:name];
            files[[ours stringByAppendingPathExtension:@"materialrecipe"]] = base;
            NSMutableDictionary *changes = [desc[@"descendantDescription"] isKindOfClass:NSDictionary.class]
                ? [desc[@"descendantDescription"] mutableCopy] : [NSMutableDictionary dictionary];
            NSMutableDictionary *dBase = [changes[@"baseMaterial"] isKindOfClass:NSDictionary.class]
                ? [changes[@"baseMaterial"] mutableCopy] : [NSMutableDictionary dictionary];
            NSMutableDictionary *dFilter = [dBase[@"materialFiltering"] isKindOfClass:NSDictionary.class]
                ? [dBase[@"materialFiltering"] mutableCopy] : [NSMutableDictionary dictionary];
            dFilter[@"blurRadius"] = mode == CHSBMatModeDisabled ? @0 : @(isfinite(blur) ? MIN(MAX(blur, 0), 100) : 0);
            if (mode == CHSBMatModeDisabled) [dFilter removeObjectForKey:@"backdropScale"];
            dBase[@"materialFiltering"] = dFilter;
            [dBase removeObjectForKey:@"tinting"];
            changes[@"baseMaterial"] = dBase;
            files[[name stringByAppendingPathExtension:@"descendantrecipe"]] =
                [NSPropertyListSerialization dataWithPropertyList:@{ @"ancestorRecipe": ours, @"descendantDescription": changes }
                                                           format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
        }
    }

    uint64_t slot = ch_sbmat_cache_slot(@"dockDark");
    uint64_t cache = slot ? ch_remote_read64(slot) : 0;
    if (!r_is_objc_ptr(cache) || !r_msg2(cache, "isKindOfClass:", r_class("NSDictionary"), 0, 0, 0)) {
        ch_logf("[SBMAT] recipe cache: %s\n", slot ? "not a dictionary in SpringBoard" : "not found");
        *why = @"CoreMaterial's recipe cache wasn't found. Check the log.";
        return false;
    }
    g_ch_sbmat_recipe_cache = cache;
    uint64_t bundleCls = r_class("NSBundle");
    if (!r_responds(bundleCls, "_setCoreMaterialOverrideRecipeBundleURL:")) {
        *why = @"This iOS version has no CoreMaterial override.";
        return false;
    }
    // Which recipes SpringBoard has used so far (open Control Center etc.
    // first to see theirs).
    uint64_t keys = r_msg2_main(cache, "allKeys", 0, 0, 0, 0);
    uint64_t sep = r_cfstr(", ");
    uint64_t joined = r_is_objc_ptr(keys) ? r_msg2_main(keys, "componentsJoinedByString:", sep, 0, 0, 0) : 0;
    ch_sbmat_cfrelease(sep);
    char list[1600] = {0};
    if (r_is_objc_ptr(joined)) r_read_nsstring(joined, list, sizeof(list));
    ch_logf("[SBMAT] recipes SpringBoard has used: %s\n", list);

    // 1. The override folder (a new one each time: NSBundle caches a
    //    folder's contents), or none.
    static char previousDir[256];
    uint64_t url = 0, dir = 0;
    if (files.count) {
        dir = ch_sbmat_write_folder(files);
        url = dir ? r_msg2(r_class("NSURL"), "fileURLWithPath:", dir, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(url)) {
            if (dir) r_release(dir);
            *why = @"The recipes couldn't be written for SpringBoard.";
            return false;
        }
    }
    r_msg2_main(bundleCls, "_setCoreMaterialOverrideRecipeBundleURL:", url, 0, 0, 0);
    uint64_t fm = r_msg2(r_class("NSFileManager"), "defaultManager", 0, 0, 0, 0);
    if (previousDir[0]) {
        uint64_t old = r_cfstr(previousDir);
        r_msg2(fm, "removeItemAtPath:error:", old, 0, 0, 0);
        ch_sbmat_cfrelease(old);
        previousDir[0] = 0;
    }
    if (dir) {
        r_read_nsstring(dir, previousDir, sizeof(previousDir));
        r_release(dir);
    }

    // 2. Forget every managed recipe, 3. load ours into the cache through a
    //    layer without a bundle (so the override folder is found).
    for (NSString *name in allNames) {
        uint64_t key = r_cfstr(name.UTF8String);
        r_msg2_main(cache, "removeObjectForKey:", key, 0, 0, 0);
        ch_sbmat_cfrelease(key);
    }
    if (files.count) {
        uint64_t layerCls = r_class("MTMaterialLayer");
        uint64_t probe = r_is_objc_ptr(layerCls) ? r_msg2_main(r_msg2_main(layerCls, "alloc", 0, 0, 0, 0), "init", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(probe)) { *why = @"CoreMaterial couldn't load the recipes."; return false; }
        for (NSString *file in files) {
            ch_logf("[GLASS] loading %s...\n", file.stringByDeletingPathExtension.UTF8String);
            uint64_t key = r_cfstr(file.stringByDeletingPathExtension.UTF8String);
            r_msg2_main(probe, "setRecipeName:", key, 0, 0, 0);
            bool loaded = r_msg2_main(cache, "objectForKey:", key, 0, 0, 0) != 0;
            ch_sbmat_cfrelease(key);
            if (loaded) ch_sbmat_note_loaded(file.stringByDeletingPathExtension);
            ch_logf("[SBMAT] %s: %s\n", file.stringByDeletingPathExtension.UTF8String, loaded ? "ours" : "not loaded");
        }
        r_release(probe);
    }

    // 4. Views that already exist: the dock, Control Center (once opened)
    //    and the Home Screen backdrop behind the app switcher. Folders and
    //    banners are made when needed and get the new recipes from the cache.
    g_ch_sbmat_disabled = [disabled copy];
    uint64_t dockView = ch_sbmat_dock_material_view();
    bool dockOK = dockView && ch_sbmat_reload_view(dockView, true);
    NSSet<NSString *> *managed = [NSSet setWithArray:allNames];
    ch_sbmat_reload_folder_icons(managed);
    ch_sbmat_reload_control_center(managed);
    ch_sbmat_reload_home_backdrop(managed);
    ch_logf("[SBMAT] applied: %lu recipe(s) changed, dock %s\n", (unsigned long)files.count,
           dockOK ? "reloaded" : dockView ? "not reloaded" : "not found");
    return true;
}


bool ch_sbmat_apply_saved(char *whyOut, size_t whyLen)
{
    if (whyOut && whyLen) whyOut[0] = '\0';
    NSDictionary *config = [NSUserDefaults.standardUserDefaults dictionaryForKey:kCHSBMatConfigKey];
    NSString *why = nil;
    bool ok = ch_sbmat_apply(config ?: @{}, &why);
    if (whyOut && whyLen) snprintf(whyOut, whyLen, "%s", why ? why.UTF8String : "");
    return ok;
}

#pragma mark - Glass Control diagnostics

static void ch_glass_class_name(uint64_t obj, char *out, size_t len)
{
    if (out && len) out[0] = '\0';
    if (!r_is_objc_ptr(obj) || !out || !len) return;
    uint64_t p = r_dlsym_call(R_TIMEOUT, "object_getClassName", obj, 0, 0, 0, 0, 0, 0, 0);
    if (!p) return;
    uint64_t copy = r_dlsym_call(R_TIMEOUT, "strdup", p, 0, 0, 0, 0, 0, 0, 0);
    if (!copy) return;
    char tmp[128] = {0};
    if (ch_remote_read(copy, tmp, sizeof(tmp) - 1)) snprintf(out, len, "%s", tmp);
    r_free(copy);
}

static bool ch_glass_view_info(uint64_t v, char *cls, size_t clsLen, char *lcls, size_t lclsLen,
                               char *recipe, size_t recipeLen, bool *hidden, double *alpha)
{
    ch_glass_class_name(v, cls, clsLen);
    if (lcls && lclsLen) lcls[0] = '\0';
    if (recipe && recipeLen) recipe[0] = '\0';
    if (hidden) *hidden = r_responds_main(v, "isHidden") && r_msg2_main(v, "isHidden", 0, 0, 0, 0) != 0;
    if (alpha) {
        *alpha = 0;
        if (r_responds_main(v, "alpha")) {
            uint64_t bits = r_msg2_main(v, "alpha", 0, 0, 0, 0);
            double a = 0;
            memcpy(&a, &bits, sizeof(a));
            *alpha = a;
        }
    }
    uint64_t layer = r_responds_main(v, "layer") ? r_msg2_main(v, "layer", 0, 0, 0, 0) : 0;
    if (r_is_objc_ptr(layer)) {
        ch_glass_class_name(layer, lcls, lclsLen);
        if (recipe && recipeLen && r_responds_main(layer, "recipeName")) {
            uint64_t rn = r_msg2_main(layer, "recipeName", 0, 0, 0, 0);
            if (r_is_objc_ptr(rn)) r_read_nsstring(rn, recipe, (int)recipeLen);
        }
    }
    return r_is_objc_ptr(v);
}

static int g_glass_walk_max_depth = 5;

static void ch_glass_walk_view(uint64_t v, int depth, bool onlyMatches, int *budget)
{
    if (!r_is_objc_ptr(v) || depth > g_glass_walk_max_depth || *budget <= 0) return;
    (*budget)--;
    char cls[128], lcls[128], recipe[128];
    bool hidden = false; double alpha = 0;
    ch_glass_view_info(v, cls, sizeof(cls), lcls, sizeof(lcls), recipe, sizeof(recipe), &hidden, &alpha);
    bool match = recipe[0] || (lcls[0] && strcmp(lcls, "CALayer") != 0)
                 || strstr(cls, "Search") || strstr(cls, "Spotlight") || strstr(cls, "Glass")
                 || strstr(cls, "Shadow") || strstr(cls, "Dock") || strstr(cls, "Blur") || strstr(cls, "Backdrop")
                 || strstr(cls, "Solarium") || strstr(cls, "Material");
    if (!onlyMatches || match) {
        ch_logf("[GLASSPROBE] %*s%s hidden=%d alpha=%.2f layer=%s recipe=%s\n",
                depth * 2, "", cls, hidden ? 1 : 0, alpha, lcls[0] ? lcls : "-", recipe[0] ? recipe : "-");
    }
    if (depth >= g_glass_walk_max_depth || !r_responds_main(v, "subviews")) return;
    uint64_t subs = r_msg2_main_retained(v, "subviews");
    if (!r_is_objc_ptr(subs)) return;
    uint64_t arr[96];
    int n = r_array_items_of_class(subs, r_class("UIView"), arr, 96);
    r_release(subs);
    for (int i = 0; i < n && *budget > 0; i++) ch_glass_walk_view(arr[i], depth + 1, onlyMatches, budget);
}

static void ch_glass_walk_layer(uint64_t layer, int depth, int *budget)
{
    if (!r_is_objc_ptr(layer) || depth > 8 || *budget <= 0) return;
    (*budget)--;
    char cls[128] = {0};
    ch_glass_class_name(layer, cls, sizeof(cls));
    char recipe[128] = {0};
    if (r_responds_main(layer, "recipeName")) {
        uint64_t rn = r_msg2_main(layer, "recipeName", 0, 0, 0, 0);
        if (r_is_objc_ptr(rn)) r_read_nsstring(rn, recipe, sizeof(recipe));
    }
    bool hasFilters = false, hasBgFilters = false, hasShadowPath = false;
    double shadowOpacity = 0;
    if (r_responds_main(layer, "filters")) hasFilters = r_msg2_main(layer, "filters", 0, 0, 0, 0) != 0;
    if (r_responds_main(layer, "backgroundFilters")) hasBgFilters = r_msg2_main(layer, "backgroundFilters", 0, 0, 0, 0) != 0;
    if (r_responds_main(layer, "shadowPath")) hasShadowPath = r_msg2_main(layer, "shadowPath", 0, 0, 0, 0) != 0;
    if (r_responds_main(layer, "shadowOpacity")) {
        uint64_t bits = r_msg2_main(layer, "shadowOpacity", 0, 0, 0, 0);
        float f = 0; uint32_t b32 = (uint32_t)bits; memcpy(&f, &b32, sizeof(f)); shadowOpacity = f;
    }
    char name[96] = {0};
    if (r_responds_main(layer, "name")) {
        uint64_t nn = r_msg2_main(layer, "name", 0, 0, 0, 0);
        if (r_is_objc_ptr(nn)) r_read_nsstring(nn, name, sizeof(name));
    }
    ch_logf("[GLASSPROBE] L%*s%s name=%s recipe=%s filters=%d bgFilters=%d shadowPath=%d shadowOpacity=%.2f\n",
            depth * 2, "", cls[0] ? cls : "?", name[0] ? name : "-", recipe[0] ? recipe : "-",
            hasFilters ? 1 : 0, hasBgFilters ? 1 : 0, hasShadowPath ? 1 : 0, shadowOpacity);
    if (depth >= 8 || !r_responds_main(layer, "sublayers")) return;
    uint64_t subs = r_msg2_main_retained(layer, "sublayers");
    if (!r_is_objc_ptr(subs)) return;
    uint64_t arr[64];
    int n = r_array_items_of_class(subs, 0, arr, 64);
    r_release(subs);
    for (int i = 0; i < n && *budget > 0; i++) ch_glass_walk_layer(arr[i], depth + 1, budget);
}

static void ch_glass_dump_ivars(uint64_t obj, const char *label)
{
    if (!r_is_objc_ptr(obj)) return;
    uint64_t cls = r_dlsym_call(R_TIMEOUT, "object_getClass", obj, 0, 0, 0, 0, 0, 0, 0);
    if (!r_is_objc_ptr(cls)) return;
    uint64_t listPtr = r_dlsym_call(R_TIMEOUT, "malloc", 8, 0, 0, 0, 0, 0, 0, 0);
    if (!listPtr) return;
    uint64_t zero = 0;
    ch_remote_write(listPtr, &zero, 8);
    uint64_t arr = r_dlsym_call(R_TIMEOUT, "class_copyIvarList", cls, listPtr, 0, 0, 0, 0, 0, 0);
    uint32_t count = 0;
    ch_remote_read(listPtr, &count, 4);
    r_free(listPtr);
    if (!arr || count > 64) { ch_logf("[GLASSPROBE] ivars %s: arr=%llx count=%u\n", label, arr, count); return; }
    ch_logf("[GLASSPROBE] ivars %s (%u):\n", label, count);
    for (uint32_t i = 0; i < count; i++) {
        uint64_t ivar = 0;
        if (!ch_remote_read(arr + i * 8, &ivar, 8) || !ivar) continue;
        uint64_t namePtr = r_dlsym_call(R_TIMEOUT, "ivar_getName", ivar, 0, 0, 0, 0, 0, 0, 0);
        if (!namePtr) continue;
        char name[128] = {0};
        ch_remote_read(namePtr, name, sizeof(name) - 1);
        uint64_t val = r_dlsym_call(R_TIMEOUT, "object_getIvar", obj, ivar, 0, 0, 0, 0, 0, 0);
        char vc[128] = {0};
        if (r_is_objc_ptr(val)) ch_glass_class_name(val, vc, sizeof(vc));
        else {
            uint64_t off = r_dlsym_call(R_TIMEOUT, "ivar_getOffset", ivar, 0, 0, 0, 0, 0, 0, 0);
            uint64_t raw = 0;
            if (off && ch_remote_read(obj + off, &raw, 8) && r_is_objc_ptr(raw)) ch_glass_class_name(raw, vc, sizeof(vc));
        }
        ch_logf("[GLASSPROBE]   %s = %s\n", name, vc[0] ? vc : "-");
    }
    r_free(arr);
}

static void ch_glass_log_direct_subviews(uint64_t v, const char *label)
{
    if (!r_is_objc_ptr(v) || !r_responds_main(v, "subviews")) return;
    uint64_t subs = r_msg2_main_retained(v, "subviews");
    if (!r_is_objc_ptr(subs)) return;
    uint64_t arr[48];
    int n = r_array_items_of_class(subs, r_class("UIView"), arr, 48);
    r_release(subs);
    char vc[128] = {0};
    ch_glass_class_name(v, vc, sizeof(vc));
    ch_logf("[GLASSPROBE] %s (%s) subviews=%d:\n", label, vc, n);
    for (int i = 0; i < n && i < 30; i++) {
        char cls[128], lcls[128], recipe[128];
        bool hidden = false; double alpha = 0;
        ch_glass_view_info(arr[i], cls, sizeof(cls), lcls, sizeof(lcls), recipe, sizeof(recipe), &hidden, &alpha);
        ch_logf("[GLASSPROBE]   [%d] %s hidden=%d alpha=%.2f layer=%s recipe=%s\n", i, cls, hidden ? 1 : 0, alpha,
                lcls[0] ? lcls : "-", recipe[0] ? recipe : "-");
    }
}

void ch_glass_probe_dock(void)
{
    uint64_t rootView = ch_sbmat_root_folder_view();
    uint64_t dock = r_is_objc_ptr(rootView) && r_responds_main(rootView, "dockView")
        ? r_msg2_main(rootView, "dockView", 0, 0, 0, 0) : 0;
    ch_logf("[GLASSPROBE] rootView=%d dock=%d\n", r_is_objc_ptr(rootView), r_is_objc_ptr(dock));
    if (!r_is_objc_ptr(dock)) { ch_logf("[GLASSPROBE] done\n"); return; }

    ch_logf("[GLASSPROBE] ---- dock ancestors ----\n");
    uint64_t cur = dock;
    for (int level = 0; level < 6 && r_is_objc_ptr(cur); level++) {
        char c[128] = {0};
        ch_glass_class_name(cur, c, sizeof(c));
        ch_logf("[GLASSPROBE] ancestor[%d] %s\n", level, c);
        ch_glass_log_direct_subviews(cur, "  children");
        if (strcmp(c, "SBRootFolderView") == 0) break;
        cur = r_responds_main(cur, "superview") ? r_msg2_main(cur, "superview", 0, 0, 0, 0) : 0;
    }

    ch_logf("[GLASSPROBE] ---- dock ivars ----\n");
    ch_glass_dump_ivars(dock, "SBDockView");
    uint64_t bg = r_responds_main(dock, "backgroundView") ? r_msg2_main(dock, "backgroundView", 0, 0, 0, 0) : 0;
    ch_glass_dump_ivars(bg, "dock.backgroundView");
    if (r_is_objc_ptr(bg)) {
        char bgc[128] = {0};
        ch_glass_class_name(bg, bgc, sizeof(bgc));
        ch_logf("[GLASSPROBE] backgroundView class=%s\n", bgc[0] ? bgc : "-");
        ch_glass_log_direct_subviews(bg, "dock.backgroundView");
        uint64_t bl = r_responds_main(bg, "layer") ? r_msg2_main(bg, "layer", 0, 0, 0, 0) : 0;
        ch_logf("[GLASSPROBE] ---- dock.backgroundView.layer tree ----\n");
        int bbudget = 120;
        ch_glass_walk_layer(bl, 0, &bbudget);
    }

    uint64_t layer = r_responds_main(dock, "layer") ? r_msg2_main(dock, "layer", 0, 0, 0, 0) : 0;
    ch_logf("[GLASSPROBE] ---- dock.layer tree ----\n");
    int budget = 100;
    ch_glass_walk_layer(layer, 0, &budget);

    if (r_is_objc_ptr(rootView)) {
        ch_logf("[GLASSPROBE] ---- rootView direct subviews ----\n");
        ch_glass_log_direct_subviews(rootView, "rootView");
        uint64_t rootLayer = r_responds_main(rootView, "layer") ? r_msg2_main(rootView, "layer", 0, 0, 0, 0) : 0;
        ch_logf("[GLASSPROBE] ---- rootView.layer tree ----\n");
        budget = 70;
        ch_glass_walk_layer(rootLayer, 0, &budget);
    }
    ch_logf("[GLASSPROBE] done\n");
}

#pragma mark - Glass Control

NSString * const kCHGlassConfigKey = @"GlasserGlassControlConfig";

typedef struct {
    const char *key;
    const char *recipes;
} CHGlassElement;

// Recipe names below are the ones SpringBoard actually instantiates on
// iOS 27 (dumped from its live MTMaterialView layers), not the legacy
// iOS 18 names:
//  - Control Center's live materials are `modules` (the 25 module views:
//    color matrix only, no blur), `overlayBackground` (background blur +
//    color matrix) and `privacyCenterBackground` (blur + tint). The old
//    `modulesBackground` / `modulesSheer` pair is not used there anymore;
//    editing the `modulesSheer` descendant recipe made SpringBoard crash
//    when Control Center loaded, so only plain recipes are edited now.
//  - The App Library backdrop is `homeScreenOverlay` (plus the iPad
//    variant), which used to be lumped in with folders. On iOS 27 the
//    visible App Library background is actually drawn by other material
//    views SpringBoard puts on the Home Screen: `homeScreenOverlayLibrarySearch`
//    (gaussianBlur + colorMatrix + colorBrightness), the progressive-blur
//    edges `overlayFeatherBlur` (x2) and `librarySearchFeatherBlur`, and the
//    zoomed knowledge backgrounds `knowledgeBackgroundZoomed` /
//    `knowledgeBackgroundDarkZoomed` (descendant recipes of SpringBoardHome
//    whose ancestor holds the blur radius). They are managed by the App
//    Library and Search Pill elements here so Glass Control reaches them;
//    names the running iOS build does not have are skipped safely by the
//    apply loop, and recipes without a `blurRadius` / `colorMatrix` are left
//    untouched by ch_glass_edit_plain / ch_glass_edit_descendant.
//  - The big full-screen App Library / search backdrop itself is
//    `coplanarLeadingTrailingBackgroundBlur` (gaussianBlur + colorSaturate +
//    colorBrightness; the recipe SBSearchBackdropView uses for the App
//    Library; it is also dirtyZero's "Clear App Library BG"). Its material
//    view is not under the root folder view, so ch_sbmat_reload_app_library
//    reloads it through the App Library controller / root backdrop views.
static const CHGlassElement kCHGlassElements[] = {
    { "dock",         "dockDark,dockLight" },
    { "ccBackground", "overlayBackground,privacyCenterBackground,modulesBackground" },
    { "ccButtons",    "modules,auxiliary" },
    { "folders",      "folderDark,folderLight,folderDarkSimplified,folderLightSimplified,folderExpandedBackgroundHome,folderExpandedBackgroundHomeSimplified" },
    { "appLibrary",   "homeScreenOverlay,homeScreenOverlay-iPad,homeScreenOverlayLibrarySearch,librarySearchFeatherBlur,overlayFeatherBlur,coplanarLeadingTrailingBackgroundBlur" },
    { "searchPill",   "spotlightBlurBackground,knowledgeBackground,knowledgeBackgroundDark,knowledgeBackgroundZoomed,knowledgeBackgroundDarkZoomed" },
    { NULL, NULL },
};

static double ch_glass_pct(id v, double fallback)
{
    double d = [v isKindOfClass:NSNumber.class] ? [v doubleValue] : fallback;
    if (!isfinite(d)) d = fallback;
    return MIN(MAX(d, 0.0), 100.0);
}

static NSArray<NSNumber *> *ch_glass_rgb_for_name(NSString *name)
{
    if ([name rangeOfString:@"Dark" options:NSCaseInsensitiveSearch].location != NSNotFound) return @[ @0.05, @0.05, @0.06 ];
    if ([name rangeOfString:@"Light" options:NSCaseInsensitiveSearch].location != NSNotFound) return @[ @0.96, @0.97, @0.99 ];
    return @[ @0.50, @0.50, @0.52 ];
}

// Opacity added by the Transparency (100 = stock glass, 0 = opaque) and
// Dimming (0 = off, 100 = heavy dark overlay) controls, as one overlay.
static bool ch_glass_overlay(NSString *name, double transparencyPct, double dimmingPct, double *outAlpha, double outRGB[3])
{
    double t = MIN(MAX(transparencyPct, 0.0), 100.0) / 100.0;
    double d = MIN(MAX(dimmingPct, 0.0), 100.0) / 100.0;
    double aT = (1.0 - t) * 0.85;
    double aD = d * 0.60;
    double totalA = 1.0 - (1.0 - aT) * (1.0 - aD);
    NSArray<NSNumber *> *rgb = ch_glass_rgb_for_name(name);
    double w = totalA > 0.0001 ? (aT * (1.0 - aD)) / totalA : 0.0;
    for (int i = 0; i < 3; i++) outRGB[i] = rgb[i].doubleValue * w;
    if (outAlpha) *outAlpha = totalA;
    return totalA > 0.0001;
}

// result = (1 - alpha) * old + alpha * rgb
static NSDictionary *ch_glass_matrix_with_overlay(NSDictionary *m, double alpha, const double rgb[3])
{
    if (![m isKindOfClass:NSDictionary.class] || alpha <= 0.0001) return m;
    double k = 1.0 - alpha;
    NSMutableDictionary *out = [m mutableCopy];
    for (int row = 1; row <= 3; row++) {
        for (int col = 1; col <= 4; col++) {
            NSString *key = [NSString stringWithFormat:@"m%d%d", row, col];
            double old = [m[key] isKindOfClass:NSNumber.class] ? [m[key] doubleValue] : (row == col ? 1.0 : 0.0);
            out[key] = @(old * k);
        }
        NSString *key5 = [NSString stringWithFormat:@"m%d5", row];
        double old5 = [m[key5] isKindOfClass:NSNumber.class] ? [m[key5] doubleValue] : 0.0;
        double v = old5 * k + alpha * rgb[row - 1];
        out[key5] = @(isfinite(v) ? v : 0.0);
    }
    return out;
}

static NSDictionary *ch_glass_tinting_with_overlay(NSDictionary *stockTinting, double alpha, const double rgb[3])
{
    if (alpha <= 0.0001) return stockTinting;
    double stockA = [stockTinting[@"tintAlpha"] isKindOfClass:NSNumber.class] ? [stockTinting[@"tintAlpha"] doubleValue] : 0.0;
    stockA = MIN(MAX(stockA, 0.0), 1.0);
    double sc[3] = { 0.5, 0.5, 0.5 };
    NSDictionary *tc = [stockTinting[@"tintColor"] isKindOfClass:NSDictionary.class] ? stockTinting[@"tintColor"] : nil;
    if (tc) {
        if ([tc[@"white"] isKindOfClass:NSNumber.class]) {
            double wv = [tc[@"white"] doubleValue];
            sc[0] = sc[1] = sc[2] = wv;
        } else {
            NSArray<NSString *> *keys = @[ @"red", @"green", @"blue" ];
            for (int i = 0; i < 3; i++) if ([tc[keys[i]] isKindOfClass:NSNumber.class]) sc[i] = [tc[keys[i]] doubleValue];
        }
    }
    double outA = 1.0 - (1.0 - stockA) * (1.0 - alpha);
    if (outA <= 0.0001) return stockTinting;
    double outC[3];
    for (int i = 0; i < 3; i++) outC[i] = MIN(MAX((sc[i] * stockA * (1.0 - alpha) + rgb[i] * alpha) / outA, 0.0), 1.0);
    return @{ @"tintAlpha": @(outA),
              @"tintColor": @{ @"alpha": @1.0, @"red": @(outC[0]), @"green": @(outC[1]), @"blue": @(outC[2]) } };
}

static NSData *ch_glass_plist_data(NSDictionary *plist)
{
    return [NSPropertyListSerialization dataWithPropertyList:plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
}

// Read-only diagnostics: names the fields a recipe really has and where its
// blur fields live (some iOS builds do not keep `blurRadius` straight under
// baseMaterial.materialFiltering, e.g. a per-style table), so a device log
// shows why an edit was skipped or had no visible effect.
static void ch_glass_collect_fields(id node, NSString *path, int depth, NSMutableArray<NSString *> *out)
{
    if (out.count >= 12 || depth > 6) return;
    if ([node isKindOfClass:NSDictionary.class]) {
        for (id key in (NSDictionary *)node) {
            if (out.count >= 12) return;
            if (![key isKindOfClass:NSString.class]) continue;
            NSString *p = path.length ? [NSString stringWithFormat:@"%@.%@", path, key] : key;
            id v = ((NSDictionary *)node)[key];
            if ([key isEqualToString:@"blurRadius"] || [key isEqualToString:@"backdropScale"] || [key isEqualToString:@"blurAtEnd"]) {
                if ([v isKindOfClass:NSNumber.class]) [out addObject:[NSString stringWithFormat:@"%@=%.2f", p, [v doubleValue]]];
                else if ([v isKindOfClass:NSArray.class]) [out addObject:[NSString stringWithFormat:@"%@[%lu]", p, (unsigned long)[v count]]];
            } else {
                ch_glass_collect_fields(v, p, depth + 1, out);
            }
        }
    } else if ([node isKindOfClass:NSArray.class]) {
        NSUInteger i = 0;
        for (id v in (NSArray *)node) {
            if (out.count >= 12) return;
            ch_glass_collect_fields(v, [NSString stringWithFormat:@"%@[%lu]", path, (unsigned long)i], depth + 1, out);
            i++;
        }
    }
}

static NSString *ch_glass_key_list(id dict)
{
    if (![dict isKindOfClass:NSDictionary.class]) return @"-";
    NSArray *keys = [(NSDictionary *)dict allKeys];
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (id k in keys) if ([k isKindOfClass:NSString.class]) [names addObject:k];
    return names.count ? [names componentsJoinedByString:@","] : @"-";
}

static void ch_glass_log_fields(NSString *tag, NSDictionary *plist)
{
    if (![plist isKindOfClass:NSDictionary.class]) return;
    NSDictionary *base = [plist[@"baseMaterial"] isKindOfClass:NSDictionary.class] ? plist[@"baseMaterial"] : nil;
    NSDictionary *filt = [base[@"materialFiltering"] isKindOfClass:NSDictionary.class] ? base[@"materialFiltering"] : nil;
    NSMutableArray<NSString *> *fields = [NSMutableArray array];
    ch_glass_collect_fields(plist, @"", 0, fields);
    NSString *fieldText = fields.count ? [fields componentsJoinedByString:@" "] : @"(no blurRadius/backdropScale)";
    ch_logf("[GLASS] %s fields: top=[%s] base=[%s] filtering=[%s] %s\n", tag.UTF8String,
            ch_glass_key_list(plist).UTF8String, ch_glass_key_list(base).UTF8String,
            ch_glass_key_list(filt).UTF8String, fieldText.UTF8String);
}

// Apple's recipe with Glass Control applied. nil when nothing changes.
static NSDictionary *ch_glass_edit_plain(NSString *name, NSDictionary *plist, double blurPct,
                                         double transpPct, double dimPct, bool hideBackground)
{
    if (![plist isKindOfClass:NSDictionary.class]) return nil;
    ch_glass_log_fields(name, plist);
    NSMutableDictionary *changed = [plist mutableCopy];
    NSDictionary *origBase = [plist[@"baseMaterial"] isKindOfClass:NSDictionary.class] ? plist[@"baseMaterial"] : nil;
    NSDictionary *origFilter = [origBase[@"materialFiltering"] isKindOfClass:NSDictionary.class] ? origBase[@"materialFiltering"] : nil;
    double beforeBlur = [origFilter[@"blurRadius"] isKindOfClass:NSNumber.class] ? [origFilter[@"blurRadius"] doubleValue] : -1.0;
    NSMutableDictionary *base = [plist[@"baseMaterial"] isKindOfClass:NSDictionary.class]
        ? [plist[@"baseMaterial"] mutableCopy] : [NSMutableDictionary dictionary];
    if (hideBackground) {
        base[@"materialFiltering"] = @{ @"blurRadius": @0 };
        [base removeObjectForKey:@"tinting"];
        changed[@"baseMaterial"] = base;
        ch_logf("[GLASS] %s: blur %.2f -> 0.00, tinting off (background disabled), matrix %d -> 0\n",
                name.UTF8String, beforeBlur, origFilter[@"colorMatrix"] != nil);
        return [changed isEqual:plist] ? nil : changed;
    }
    NSMutableDictionary *filtering = [base[@"materialFiltering"] isKindOfClass:NSDictionary.class]
        ? [base[@"materialFiltering"] mutableCopy] : [NSMutableDictionary dictionary];
    bool touched = false;
    if ([filtering[@"blurRadius"] isKindOfClass:NSNumber.class]) {
        double stockBlur = [filtering[@"blurRadius"] doubleValue];
        double newBlur = stockBlur * blurPct / 100.0;
        newBlur = round(newBlur * 100.0) / 100.0;
        if (fabs(newBlur - stockBlur) > 0.001) {
            filtering[@"blurRadius"] = @(MIN(MAX(newBlur, 0.0), 100.0));
            touched = true;
        }
    }
    double alpha = 0, rgb[3] = { 0, 0, 0 };
    bool canTint = [filtering[@"colorMatrix"] isKindOfClass:NSDictionary.class]
        || [filtering[@"blurRadius"] isKindOfClass:NSNumber.class];
    if (canTint && ch_glass_overlay(name, transpPct, dimPct, &alpha, rgb)) {
        if ([filtering[@"colorMatrix"] isKindOfClass:NSDictionary.class]) {
            filtering[@"colorMatrix"] = ch_glass_matrix_with_overlay(filtering[@"colorMatrix"], alpha, rgb);
            touched = true;
        } else {
            NSDictionary *stockTint = [plist[@"baseMaterial"][@"tinting"] isKindOfClass:NSDictionary.class]
                ? plist[@"baseMaterial"][@"tinting"] : nil;
            NSDictionary *newTint = ch_glass_tinting_with_overlay(stockTint, alpha, rgb);
            if (![newTint isEqual:stockTint]) {
                base[@"tinting"] = newTint;
                touched = true;
            }
        }
    }
    double afterBlur = [filtering[@"blurRadius"] isKindOfClass:NSNumber.class] ? [filtering[@"blurRadius"] doubleValue] : -1.0;
    ch_logf("[GLASS] %s: blur %.2f -> %.2f, colorMatrix %d -> %d, tinting %d -> %d, changed=%d\n",
            name.UTF8String, beforeBlur, afterBlur,
            origFilter[@"colorMatrix"] != nil, filtering[@"colorMatrix"] != nil,
            origBase[@"tinting"] != nil, base[@"tinting"] != nil, touched ? 1 : 0);
    if (!touched) return nil;
    base[@"materialFiltering"] = filtering;
    changed[@"baseMaterial"] = base;
    return [changed isEqual:plist] ? nil : changed;
}

// Descendant recipes (e.g. Control Center's modulesSheer, whose ancestor
// modules holds the color matrix): ours points at an edited copy of the
// ancestor and keeps Apple's descendant changes, editing its blur radius.
// Returns true and the two recipe files when something changes.
static bool ch_glass_edit_descendant(NSString *name, NSDictionary *desc, double blurPct,
                                     double transpPct, double dimPct, bool hideBackground,
                                     NSData **outAncestorData, NSData **outDescData)
{
    NSString *ancestor = [desc[@"ancestorRecipe"] isKindOfClass:NSString.class] ? desc[@"ancestorRecipe"] : nil;
    NSURL *ancUrl = ancestor ? ch_sbmat_system_recipe_url(ancestor) : nil;
    NSData *ancData = ancUrl ? [NSData dataWithContentsOfURL:ancUrl] : nil;
    NSDictionary *ancPlist = ancData ? [NSPropertyListSerialization propertyListWithData:ancData options:0 format:NULL error:nil] : nil;
    if (![ancPlist isKindOfClass:NSDictionary.class]) return false;
    ch_logf("[GLASS] %s: ancestor=%s\n", name.UTF8String, ancestor.UTF8String);
    ch_glass_log_fields([name stringByAppendingString:@" (ancestor)"], ancPlist);
    ch_glass_log_fields([name stringByAppendingString:@" (descendant)"], desc);

    NSMutableDictionary *ancChanged = [ancPlist mutableCopy];
    NSMutableDictionary *ancBase = [ancPlist[@"baseMaterial"] isKindOfClass:NSDictionary.class]
        ? [ancPlist[@"baseMaterial"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *ancFilter = [ancBase[@"materialFiltering"] isKindOfClass:NSDictionary.class]
        ? [ancBase[@"materialFiltering"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *changes = [desc[@"descendantDescription"] isKindOfClass:NSDictionary.class]
        ? [desc[@"descendantDescription"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *dBase = [changes[@"baseMaterial"] isKindOfClass:NSDictionary.class]
        ? [changes[@"baseMaterial"] mutableCopy] : [NSMutableDictionary dictionary];
    NSMutableDictionary *dFilter = [dBase[@"materialFiltering"] isKindOfClass:NSDictionary.class]
        ? [dBase[@"materialFiltering"] mutableCopy] : [NSMutableDictionary dictionary];
    bool ancTouched = false, descTouched = false;
    double blurBefore = -1.0, blurAfter = -1.0;
    bool blurFromDesc = false;

    if (hideBackground) {
        ancFilter = [@{ @"blurRadius": @0 } mutableCopy];
        [ancBase removeObjectForKey:@"tinting"];
        ancTouched = true;
        dFilter[@"blurRadius"] = @0;
        [dFilter removeObjectForKey:@"backdropScale"];
        [dBase removeObjectForKey:@"tinting"];
        descTouched = true;
    } else {
        NSMutableDictionary *blurFilter = [dFilter[@"blurRadius"] isKindOfClass:NSNumber.class] ? dFilter : ancFilter;
        if ([blurFilter[@"blurRadius"] isKindOfClass:NSNumber.class]) {
            double stockBlur = [blurFilter[@"blurRadius"] doubleValue];
            double newBlur = round(stockBlur * blurPct / 100.0 * 100.0) / 100.0;
            newBlur = MIN(MAX(newBlur, 0.0), 100.0);
            blurBefore = stockBlur;
            blurFromDesc = (blurFilter == dFilter);
            if (fabs(newBlur - stockBlur) > 0.001) {
                blurFilter[@"blurRadius"] = @(newBlur);
                if (blurFilter == dFilter) descTouched = true; else ancTouched = true;
            }
            blurAfter = [blurFilter[@"blurRadius"] doubleValue];
        }
        double alpha = 0, rgb[3] = { 0, 0, 0 };
        if (ch_glass_overlay(name, transpPct, dimPct, &alpha, rgb)) {
            if ([ancFilter[@"colorMatrix"] isKindOfClass:NSDictionary.class]) {
                ancFilter[@"colorMatrix"] = ch_glass_matrix_with_overlay(ancFilter[@"colorMatrix"], alpha, rgb);
                ancTouched = true;
            } else {
                NSDictionary *stockTint = [dBase[@"tinting"] isKindOfClass:NSDictionary.class] ? dBase[@"tinting"]
                    : ([ancBase[@"tinting"] isKindOfClass:NSDictionary.class] ? ancBase[@"tinting"] : nil);
                NSDictionary *newTint = ch_glass_tinting_with_overlay(stockTint, alpha, rgb);
                if (![newTint isEqual:stockTint]) {
                    dBase[@"tinting"] = newTint;
                    descTouched = true;
                }
            }
        }
    }
    ch_logf("[GLASS] %s: blur %.2f -> %.2f (%s), desc backdropScale %.2f, anc colorMatrix %d -> %d, desc tinting %d, changed anc=%d desc=%d\n",
            name.UTF8String, blurBefore, blurAfter, blurFromDesc ? "descendant" : "ancestor",
            [dFilter[@"backdropScale"] isKindOfClass:NSNumber.class] ? [dFilter[@"backdropScale"] doubleValue] : -1.0,
            ancPlist[@"baseMaterial"][@"materialFiltering"][@"colorMatrix"] != nil, ancFilter[@"colorMatrix"] != nil,
            dBase[@"tinting"] != nil, ancTouched ? 1 : 0, descTouched ? 1 : 0);
    if (!ancTouched && !descTouched) return false;

    ancBase[@"materialFiltering"] = ancFilter;
    ancChanged[@"baseMaterial"] = ancBase;
    if (dFilter.count) dBase[@"materialFiltering"] = dFilter;
    if (dBase.count) changes[@"baseMaterial"] = dBase;
    NSString *ours = [@"laraext-" stringByAppendingString:name];
    NSDictionary *descPlist = @{ @"ancestorRecipe": ours, @"descendantDescription": changes };
    NSData *ad = ch_glass_plist_data(ancChanged);
    NSData *dd = ch_glass_plist_data(descPlist);
    if (!ad || !dd) return false;
    if (outAncestorData) *outAncestorData = ad;
    if (outDescData) *outDescData = dd;
    return true;
}

bool ch_glass_apply(NSDictionary *config, NSString **why)
{
    __autoreleasing NSString *dummy = nil;
    if (!why) why = &dummy;
    ch_sbmat_reload_begin();
    if (![config isKindOfClass:NSDictionary.class]) config = @{};
    NSDictionary *global = [config[@"global"] isKindOfClass:NSDictionary.class] ? config[@"global"] : @{};
    NSDictionary *elements = [config[@"elements"] isKindOfClass:NSDictionary.class] ? config[@"elements"] : @{};
    bool dockDisabler = [config[@"dockDisabler"] boolValue];
    double gBlur = ch_glass_pct(global[@"blur"], 100.0);
    double gTransp = ch_glass_pct(global[@"transparency"], 100.0);
    double gDim = ch_glass_pct(global[@"dimming"], 0.0);
    ch_logf("[GLASS] apply dockDisabler=%d global blur=%.0f transparency=%.0f dimming=%.0f\n",
            dockDisabler ? 1 : 0, gBlur, gTransp, gDim);

    NSMutableArray<NSString *> *allNames = [NSMutableArray array];
    NSMutableSet<NSString *> *disabled = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSData *> *files = [NSMutableDictionary dictionary];
    for (const CHGlassElement *el = kCHGlassElements; el->key; el++) {
        NSArray<NSString *> *recipes = [@(el->recipes) componentsSeparatedByString:@","];
        NSDictionary *c = [elements[@(el->key)] isKindOfClass:NSDictionary.class] ? elements[@(el->key)] : nil;
        bool included = c ? (c[@"included"] ? [c[@"included"] boolValue] : YES) : YES;
        bool custom = c ? [c[@"custom"] boolValue] : NO;
        double blur = custom ? ch_glass_pct(c[@"blur"], gBlur) : gBlur;
        double transp = custom ? ch_glass_pct(c[@"transparency"], gTransp) : gTransp;
        double dim = custom ? ch_glass_pct(c[@"dimming"], gDim) : gDim;
        bool hide = strcmp(el->key, "dock") == 0 && dockDisabler;
        bool active = hide || included;
        if (hide) included = true;
        ch_logf("[GLASS] %s: %s%s\n", el->key,
                !active ? "untouched" : hide ? "background disabled" : "active",
                active && !hide ? [[NSString stringWithFormat:@" blur=%.0f transparency=%.0f dimming=%.0f", blur, transp, dim] UTF8String] : "");
        for (NSString *name in recipes) {
            [allNames addObject:name];
            [allNames addObject:[@"laraext-" stringByAppendingString:name]];
            if (!active) continue;
            if (hide) [disabled addObject:name];

            NSURL *url = ch_sbmat_system_recipe_url(name);
            if (url) {
                NSData *data = [NSData dataWithContentsOfURL:url];
                NSDictionary *plist = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
                if (![plist isKindOfClass:NSDictionary.class]) { ch_logf("[GLASS] %s: missing on this iOS\n", name.UTF8String); continue; }
                NSDictionary *edited = ch_glass_edit_plain(name, plist, blur, transp, dim, hide);
                if (!edited) {
                    ch_logf("[GLASS] %s: no editable blurRadius/colorMatrix, skipped\n", name.UTF8String);
                    continue;
                }
                NSData *out = ch_glass_plist_data(edited);
                if (out) files[[name stringByAppendingPathExtension:@"materialrecipe"]] = out;
                continue;
            }
            NSDictionary *desc = ch_sbmat_system_descendant(name);
            if (!desc) { ch_logf("[GLASS] %s: not on this iOS version, skipped\n", name.UTF8String); continue; }
            NSData *ancData = nil, *descData = nil;
            if (!ch_glass_edit_descendant(name, desc, blur, transp, dim, hide, &ancData, &descData)) {
                ch_logf("[GLASS] %s: descendant skipped (ancestor or editable field not found)\n", name.UTF8String);
                continue;
            }
            NSString *ours = [@"laraext-" stringByAppendingString:name];
            files[[ours stringByAppendingPathExtension:@"materialrecipe"]] = ancData;
            files[[name stringByAppendingPathExtension:@"descendantrecipe"]] = descData;
        }
    }

    uint64_t slot = ch_sbmat_cache_slot(@"dockDark");
    uint64_t cache = slot ? ch_remote_read64(slot) : 0;
    if (!r_is_objc_ptr(cache) || !r_msg2(cache, "isKindOfClass:", r_class("NSDictionary"), 0, 0, 0)) {
        ch_logf("[GLASS] recipe cache: %s\n", slot ? "not a dictionary in SpringBoard" : "not found");
        *why = @"CoreMaterial's recipe cache wasn't found. Check the log.";
        return false;
    }
    g_ch_sbmat_recipe_cache = cache;
    uint64_t bundleCls = r_class("NSBundle");
    if (!r_responds(bundleCls, "_setCoreMaterialOverrideRecipeBundleURL:")) {
        *why = @"This iOS version has no CoreMaterial override.";
        return false;
    }

    static char previousDir[256];
    uint64_t url = 0, dir = 0;
    if (files.count) {
        dir = ch_sbmat_write_folder(files);
        url = dir ? r_msg2(r_class("NSURL"), "fileURLWithPath:", dir, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(url)) {
            if (dir) r_release(dir);
            *why = @"The recipes couldn't be written for SpringBoard.";
            return false;
        }
    }
    r_msg2_main(bundleCls, "_setCoreMaterialOverrideRecipeBundleURL:", url, 0, 0, 0);
    uint64_t fm = r_msg2(r_class("NSFileManager"), "defaultManager", 0, 0, 0, 0);
    if (previousDir[0]) {
        uint64_t old = r_cfstr(previousDir);
        r_msg2(fm, "removeItemAtPath:error:", old, 0, 0, 0);
        ch_sbmat_cfrelease(old);
        previousDir[0] = 0;
    }
    if (dir) {
        r_read_nsstring(dir, previousDir, sizeof(previousDir));
        r_release(dir);
    }

    for (NSString *name in allNames) {
        uint64_t key = r_cfstr(name.UTF8String);
        r_msg2_main(cache, "removeObjectForKey:", key, 0, 0, 0);
        ch_sbmat_cfrelease(key);
    }
    if (files.count) {
        uint64_t layerCls = r_class("MTMaterialLayer");
        uint64_t probe = r_is_objc_ptr(layerCls) ? r_msg2_main(r_msg2_main(layerCls, "alloc", 0, 0, 0, 0), "init", 0, 0, 0, 0) : 0;
        if (!r_is_objc_ptr(probe)) { *why = @"CoreMaterial couldn't load the recipes."; return false; }
        for (NSString *file in files) {
            uint64_t key = r_cfstr(file.stringByDeletingPathExtension.UTF8String);
            r_msg2_main(probe, "setRecipeName:", key, 0, 0, 0);
            bool loaded = r_msg2_main(cache, "objectForKey:", key, 0, 0, 0) != 0;
            ch_sbmat_cfrelease(key);
            if (loaded) ch_sbmat_note_loaded(file.stringByDeletingPathExtension);
            ch_logf("[GLASS] %s: %s\n", file.stringByDeletingPathExtension.UTF8String, loaded ? "ours" : "not loaded");
        }
        r_release(probe);
    }

    g_ch_sbmat_disabled = [disabled copy];
    NSSet<NSString *> *managed = [NSSet setWithArray:allNames];
    uint64_t dockView = ch_sbmat_dock_material_view();
    bool dockOK = dockView && ch_sbmat_reload_view(dockView, true);
    uint64_t rootView = ch_sbmat_root_folder_view();
    uint64_t dock = r_is_objc_ptr(rootView) && r_responds_main(rootView, "dockView")
        ? r_msg2_main(rootView, "dockView", 0, 0, 0, 0) : 0;
    if (!dockOK && r_is_objc_ptr(dock)) dockOK = ch_sbmat_reload_views_under(dock, managed, "Dock", true) > 0;
    ch_sbmat_reload_folder_icons(managed);
    ch_sbmat_reload_control_center(managed);
    ch_sbmat_reload_home_backdrop(managed);
    ch_sbmat_reload_app_library(managed);
    // Search background (SBSearchBackdropView, recipe knowledgeBackground*) and
    // any other matching material views on the Home Screen.
    int homeReloaded = r_is_objc_ptr(rootView)
        ? ch_sbmat_reload_views_under(rootView, managed, "Home Screen", true) : 0;
    // Every window, not only the Home Screen's root folder view: Spotlight,
    // the Today view and the App Library search backdrops live across
    // SpringBoard's window subtrees too. Views already reloaded above are
    // skipped (ch_sbmat_reload_view); weighting stays false here.
    ch_sbmat_reload_all_windows(managed);
    ch_logf("[GLASS] applied: %lu recipe file(s), dock %s, home screen %d reloaded\n", (unsigned long)files.count,
            dockOK ? "reloaded" : "not found", homeReloaded);
    return true;
}

// Cleanly exits SpringBoard so launchd restarts it (a respring), e.g. after
// Dock/Glass preference keys were written. Must be called on an active
// SpringBoard RemoteCall session; the call never returns remotely.
void ch_glass_exit_springboard(void)
{
    ch_logf("[GLASS] exiting SpringBoard for respring\n");
    r_dlsym_call(R_TIMEOUT, "exit", 0, 0, 0, 0, 0, 0, 0, 0);
}

bool ch_glass_apply_saved(char *whyOut, size_t whyLen)
{
    if (whyOut && whyLen) whyOut[0] = '\0';
    NSDictionary *config = [NSUserDefaults.standardUserDefaults dictionaryForKey:kCHGlassConfigKey];
    NSString *why = nil;
    bool ok = ch_glass_apply(config ?: @{}, &why);
    if (whyOut && whyLen) snprintf(whyOut, whyLen, "%s", why ? why.UTF8String : "");
    return ok;
}
