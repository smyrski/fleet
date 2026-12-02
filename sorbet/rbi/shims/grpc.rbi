# typed: true

# The temporalio gem's generated service stubs inherit from GRPC::ClientStub, which Tapioca
# cannot see because grpc is loaded lazily. Declare it as a class so the RBIs resolve.
module GRPC; end
class GRPC::ClientStub; end

# Constants the temporalio RBI references from gems that are loaded lazily (grpc,
# google-protobuf) or that Tapioca could not resolve. Declared here so `srb tc` is clean
# without a local todo.rbi.
module GRPC::Core; end
class GRPC::Core::ChannelCredentials; end
module GRPC::GenericService; end
class Google::Protobuf::Struct; end
class Google::Protobuf::Value; end
class Temporalio::Client::Connection::PayloadLimitsOptions; end
