// Copyright 2019-2020 CoreOffice contributors
// Modified for Bailey: value-only decoding of verified package members.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.
//
//  Created by Max Desiatov on 31/10/2018.
//

public struct Worksheet: Decodable {
  public let data: Data
  public let mergeCells: MergeCells?

  public struct Data: Decodable {
    public let rows: [Row]

    enum CodingKeys: String, CodingKey {
      case rows = "row"
    }
  }

  enum CodingKeys: String, CodingKey {
    case data = "sheetData"
    case mergeCells
  }
}

public struct Row: Decodable {
  public let reference: UInt?

  public let cells: [Cell]

  enum CodingKeys: String, CodingKey {
    case cells = "c"
    case reference = "r"
  }
}

public struct MergeCells: Decodable {
  public let count: Int?
  public let items: [MergeCell]

  enum CodingKeys: String, CodingKey {
    case items = "mergeCell"
    case count
  }
}

public struct MergeCell: Decodable {
  /// A reference of format "A1:F1"
  public let reference: String

  enum CodingKeys: String, CodingKey {
    case reference = "ref"
  }
}

public struct InlineString: Decodable {
  public let text: String?
  public let richText: [RichText]

  enum CodingKeys: String, CodingKey {
    case text = "t"
    case richText = "r"
  }
}
