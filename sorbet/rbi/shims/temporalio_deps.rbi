# typed: true

# The temporalio RBI references protobuf well-known types and gRPC classes that Tapioca
# cannot see (google-protobuf is a native extension, grpc is loaded lazily). Declare the
# constants so the generated RBI resolves without hidden definitions.
module Google; end
module Google::Protobuf; end
class Google::Protobuf::Value; end
class Google::Protobuf::Struct; end

module GRPC::GenericService; end
module GRPC::Core; end
class GRPC::Core::ChannelCredentials; end

class Temporalio::Client::Connection::PayloadLimitsOptions; end
