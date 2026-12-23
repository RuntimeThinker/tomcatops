# Host sizing rules. New-TomcatInstance.ps1 applies these to each host's detected RAM and vCPU count.
# Heap per instance = (host RAM - OsReserveMb) x HeapShare / number of platform instances on the host (all clusters that list it),
# then limited to MaxHeapMb (if set). Thread cap per instance = ThreadsPerCpu x vCPU / the same number.
# A cluster can have its own copy in servers\levels\<cluster>\sizing.psd1 (for example a small test cluster on a shared server).
@{
    OsReserveMb   = 4096   # RAM kept for the OS and other services on the host
    HeapShare     = 0.6    # share of the remaining RAM given to instance heaps
    ThreadsPerCpu = 50     # cap on MaxThreads per vCPU, split across instances on the host
    # MaxHeapMb   = 8192   # optional ceiling per instance
    # MinHeapMb   = 256    # the install stops if the heap would be smaller (default 256)
}
