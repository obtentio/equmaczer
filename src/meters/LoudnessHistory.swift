/// Bounded chronological storage. Appending an hour's next block overwrites one
/// cell; it never shifts the remaining 35,999 energies. Control side only.
struct LoudnessHistory: RandomAccessCollection {
    typealias Index = Int
    private var storage: [Double] = []
    private var head = 0
    private(set) var count = 0
    let capacity: Int
    var startIndex: Int { 0 }
    var endIndex: Int { count }
    subscript(index: Int) -> Double { storage[(head + index) % capacity] }

    init(capacity: Int) { self.capacity = capacity }

    mutating func append(contentsOf values: [Double]) {
        for value in values {
            if count < capacity {
                storage.append(value)
                count += 1
            } else {
                storage[head] = value
                head = (head + 1) % capacity
            }
        }
    }

    mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
        head = 0
        count = 0
    }
}
