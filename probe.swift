import Network
let c: NWConnection.SendCompletion = .delivered
print(c)
let d: NWConnection.SendCompletion = .content(NWConnection.ContentContext.defaultMessage)
print(d)
