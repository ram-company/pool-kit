import Foundation
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolPeopleFile
import Testing

@Suite struct PeopleFileTests {
    @Test func aPeopleFileWrittenBeforeTheMoveReadsAndWritesTheSame() throws {
        let fixture = Data(peopleFileWrittenBeforeTheMove.utf8)
        let url = temporaryURL("people").appendingPathExtension("json")
        try fixture.write(to: url)
        let record = try JSONPeopleStore(url: url).load()

        #expect(record.format == "pool-people/1")
        #expect(record.revision == 11)
        #expect(record.people.map(\.id) == ["p1", "p2", "p3", "p4"])
        #expect(record.people.map(\.name) == ["Ada Example", "Benji Sample", "Cleo Test", "Dana Placeholder"])
        #expect(record.people.map(\.imported) == [nil, nil, nil, "IMPORTED-1"])
        #expect(record.people.allSatisfy { !$0.hidden && $0.cover == nil })
        try #require(record.decisions.map(\.id) == Array(1...11))
        let kinds = record.decisions.map { decision -> String in
            switch decision.kind {
            case .assign: "assign"
            case .reject: "reject"
            case .rejectPhoto: "rejectPhoto"
            case .merge: "merge"
            case .different: "different"
            case .ignore: "ignore"
            case .undo: "undo"
            case .rename: "rename"
            }
        }
        #expect(kinds == ["assign", "assign", "rename", "assign", "merge", "reject", "rejectPhoto", "different", "ignore", "assign", "undo"])
        #expect(record.decisions[10].kind == .undo(9))
        #expect(record.decisions[2].kind == .rename(person: "p2", from: "Ben Sample", to: "Benji Sample"))
        #expect(record.decisions[4].kind == .merge(from: "p3", into: "p1"))
        // The undone ignore stays in the file and no longer holds.
        #expect(record.effective.map(\.id) == [1, 2, 3, 4, 5, 6, 7, 8, 10])
        #expect(record.canonical("p3") == "p1")

        // Written again by the store into an empty folder: byte for byte the file it read.
        let again = JSONPeopleStore(url: temporaryURL("people").appendingPathExtension("json"))
        try again.save(record, replacing: 0)
        #expect(try Data(contentsOf: again.url) == fixture)
    }
}

@Suite struct PeopleStoreTests {
    private let anchor = FaceAnchor(photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2))

    @Test func aWriterThatHoldsTheLockMakesASaveSayLockedNotUnwritable() throws {
        let url = temporaryURL("people").appendingPathExtension("json")
        var store = JSONPeopleStore(url: url)
        store.lockAttempts = 2
        let holder = open(url.path + ".lock", O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(holder >= 0)
        defer { close(holder) }
        try #require(flock(holder, LOCK_EX | LOCK_NB) == 0)
        #expect {
            try store.save(PeopleRecord(), replacing: 0)
        } throws: { error in
            guard case .locked = error as? PeopleError else { return false }
            return true
        }
    }

    @Test func eightWritersAtOnceAllGetTheirDecisionIntoTheFile() async throws {
        let url = temporaryURL("people").appendingPathExtension("json"), anchor = anchor
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<8 {
                group.addTask { _ = try? JSONPeopleStore(url: url).apply(.name(faces: [anchor], name: "Person \(index)", merge: false)) }
            }
        }
        let record = try JSONPeopleStore(url: url).load()
        #expect(Set(record.people.map(\.name)).count == 8)
        #expect(record.revision == 8)
        #expect(!FileManager.default.fileExists(atPath: url.path + ".partial"))
    }
}

func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "pool-\(name)-\(UUID().uuidString)")
}

// Written by pool before the people code moved into PoolKit; never regenerate it from newer code.
let peopleFileWrittenBeforeTheMove = """
{
  "decisions" : [
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 1,
      "kind" : {
        "assign" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.1,
                "y" : 0.25
              },
              "photo" : "photo-a"
            },
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.4,
                "y" : 0.25
              },
              "photo" : "photo-b"
            }
          ],
          "person" : "p1"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 2,
      "kind" : {
        "assign" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.2,
                "y" : 0.25
              },
              "photo" : "photo-c"
            }
          ],
          "person" : "p2"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 3,
      "kind" : {
        "rename" : {
          "from" : "Ben Sample",
          "person" : "p2",
          "to" : "Benji Sample"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 4,
      "kind" : {
        "assign" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.3,
                "y" : 0.25
              },
              "photo" : "photo-d"
            }
          ],
          "person" : "p3"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 5,
      "kind" : {
        "merge" : {
          "from" : "p3",
          "into" : "p1"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 6,
      "kind" : {
        "reject" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.5,
                "y" : 0.25
              },
              "photo" : "photo-e"
            }
          ],
          "person" : "p1"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 7,
      "kind" : {
        "rejectPhoto" : {
          "person" : "p2",
          "photo" : "photo-f"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 8,
      "kind" : {
        "different" : {
          "_0" : {
            "faces" : {
              "_0" : [
                {
                  "box" : {
                    "height" : 0.3,
                    "width" : 0.2,
                    "x" : 0.6,
                    "y" : 0.25
                  },
                  "photo" : "photo-g"
                }
              ]
            }
          },
          "_1" : {
            "person" : {
              "_0" : "p1"
            }
          }
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 9,
      "kind" : {
        "ignore" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.15,
                "y" : 0.25
              },
              "photo" : "photo-h"
            }
          ]
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 10,
      "kind" : {
        "assign" : {
          "faces" : [
            {
              "box" : {
                "height" : 0.3,
                "width" : 0.2,
                "x" : 0.35,
                "y" : 0.25
              },
              "photo" : "photo-i"
            }
          ],
          "person" : "p4"
        }
      }
    },
    {
      "date" : "2026-11-24T16:05:13Z",
      "id" : 11,
      "kind" : {
        "undo" : {
          "_0" : 9
        }
      }
    }
  ],
  "format" : "pool-people/1",
  "nextDecision" : 12,
  "nextPerson" : 5,
  "people" : [
    {
      "hidden" : false,
      "id" : "p1",
      "name" : "Ada Example"
    },
    {
      "hidden" : false,
      "id" : "p2",
      "name" : "Benji Sample"
    },
    {
      "hidden" : false,
      "id" : "p3",
      "name" : "Cleo Test"
    },
    {
      "hidden" : false,
      "id" : "p4",
      "imported" : "IMPORTED-1",
      "name" : "Dana Placeholder"
    }
  ],
  "revision" : 11
}
"""
