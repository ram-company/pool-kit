import Foundation

// MARK: - TopKBuffer

struct TopKBuffer<Element> {
    var elements: [Element] {
        heap.sorted { score($0) > score($1) }
    }

    let limit: Int
    let score: (Element) -> Float

    private var heap = [Element]()

    init(limit: Int, score: @escaping (Element) -> Float) {
        self.limit = limit
        self.score = score
    }

    mutating func insert(_ element: Element) {
        guard limit > 0 else {
            return
        }

        if heap.count < limit {
            heap.append(element)
            siftUp(from: heap.count - 1)
            return
        }

        guard let currentLowest = heap.first, score(element) > score(currentLowest) else {
            return
        }
        heap[0] = element
        siftDown(from: 0)
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard score(heap[child]) < score(heap[parent]) else {
                break
            }
            heap.swapAt(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        while true {
            let left = parent * 2 + 1
            let right = left + 1
            var smallest = parent

            if left < heap.count, score(heap[left]) < score(heap[smallest]) {
                smallest = left
            }
            if right < heap.count, score(heap[right]) < score(heap[smallest]) {
                smallest = right
            }
            guard smallest != parent else {
                return
            }

            heap.swapAt(parent, smallest)
            parent = smallest
        }
    }
}
