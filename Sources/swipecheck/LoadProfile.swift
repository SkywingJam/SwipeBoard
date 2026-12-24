import Foundation
import Darwin
import SwipeCore

/// `swipecheck --load-profile 资源目录`：按 App 启动的顺序从 App 包的资源目录（`SwipeBoard.app/Contents/Resources`）
/// 加载中英文解码器，报多用了多少内存、花了多久。门禁用它量 App 真正走的加载路径。每次用新进程跑。
func runLoadProfile(resources: URL) throws {
    let base = MemoryNow(), start = DispatchTime.now().uptimeNanoseconds
    let en = try Lexicon.loadDecoder(named: "words-en", resourceDirectory: resources, sourceDirectory: nil)
    try Lexicon.installBigrams(named: "bigrams-en", into: en, resourceDirectory: resources, sourceDirectory: nil)
    let zh = try Lexicon.loadDecoder(named: "pinyin-zh", resourceDirectory: resources, sourceDirectory: nil)
    let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000, now = MemoryNow()
    withExtendedLifetime((en, zh)) {
        print(String(format: "脏页 %.2f MB，占用 %.2f MB，%.1f ms", now.dirty - base.dirty, now.footprint - base.footprint, ms))
    }
}

/// 某一刻的内存，单位 MB。占用（phys_footprint）和“活动监视器”同一口径，但被释放又重新用上的 malloc 页可能漏算，
/// 所以另把各内存区的脏页（含压缩、换出的）加起来。映射文件的干净页不算。
struct MemoryNow {
    let footprint: Double, dirty: Double

    init() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var all = 0
        var address: mach_vm_address_t = 0, size: mach_vm_size_t = 0, depth: natural_t = 0
        while true {
            var region = vm_region_submap_info_data_64_t()
            var n = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &region) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &n)
                }
            }
            guard kr == KERN_SUCCESS else { break }
            if region.is_submap != 0 { depth += 1; continue }
            // 系统共享库的数据页（共享区里的）每个进程都有，不算。
            if region.share_mode != UInt8(SM_SHARED), depth == 0 {
                all += Int(region.pages_dirtied) + Int(region.pages_swapped_out)
            }
            address += size
        }
        footprint = Double(info.phys_footprint) / 1_048_576
        dirty = Double(all * Int(vm_kernel_page_size)) / 1_048_576
    }
}
