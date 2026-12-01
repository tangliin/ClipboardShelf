import AppKit

// Subscriptions and the cache are confined to the UI thread. Only the read-only
// store lookup and ImageIO thumbnail decode run on the two workers.
final class HistoryThumbnails {
    typealias Load = (Int64) -> CGImage?
    private final class Job {
        let operation = BlockOperation()
        var observers: [UUID: (CGImage?) -> Void] = [:]
    }

    private let load: Load
    private let workers = OperationQueue()
    private let cache = NSCache<NSNumber, CGImage>()
    private var jobs: [Int64: Job] = [:]

    init(load: @escaping Load) {
        self.load = load
        workers.name = "ClipboardShelf.ImageThumbnails"
        workers.qualityOfService = .utility
        workers.maxConcurrentOperationCount = 2
        cache.countLimit = 80
        cache.totalCostLimit = 4 * 1024 * 1024
    }

    deinit { workers.cancelAllOperations() }

    func request(id: Int64, ready: @escaping (CGImage?) -> Void) -> () -> Void {
        precondition(Thread.isMainThread)
        if let image = cache.object(forKey: NSNumber(value: id)) {
            ready(image)
            return {}
        }
        let token = UUID()
        let job = jobs[id] ?? Job()
        job.observers[token] = ready
        if jobs[id] == nil {
            jobs[id] = job
            job.operation.addExecutionBlock { [weak self, weak job, load] in
                guard let job, !job.operation.isCancelled else { return }
                let image = autoreleasepool { load(id) }
                guard !job.operation.isCancelled else { return }
                DispatchQueue.main.async { [weak self, weak job] in
                    guard let self, let job, self.jobs[id] === job else { return }
                    self.jobs[id] = nil
                    if let image {
                        self.cache.setObject(image, forKey: NSNumber(value: id), cost: image.bytesPerRow * image.height)
                    }
                    for finish in job.observers.values { finish(image) }
                }
            }
            workers.addOperation(job.operation)
        }
        return { [weak self, weak job] in
            guard let self, let job, self.jobs[id] === job else { return }
            job.observers[token] = nil
            if job.observers.isEmpty {
                job.operation.cancel()
                self.jobs[id] = nil
            }
        }
    }
}
