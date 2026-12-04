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
//  Created by Max Desiatov on 18/11/2018.
//

public struct SharedStrings: Decodable {
  public struct Item: Decodable {
    public let text: String?
    public let richText: [RichText]

    enum CodingKeys: String, CodingKey {
      case text = "t"
      case richText = "r"
    }
  }

  public let uniqueCount: UInt?
  public let items: [Item]

  enum CodingKeys: String, CodingKey {
    case items = "si"
    case uniqueCount
  }
}

public struct RichText: Decodable {
  public let text: String?

  enum CodingKeys: String, CodingKey {
    case text = "t"
  }
}
