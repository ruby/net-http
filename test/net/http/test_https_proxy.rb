# frozen_string_literal: false
begin
  require 'net/https'
rescue LoadError
end
require 'test/unit'

return unless defined?(OpenSSL::SSL)

class HTTPSProxyTest < Test::Unit::TestCase
  def test_https_proxy_authentication
    TCPServer.open("127.0.0.1", 0) {|serv|
      _, port, _, _ = serv.addr
      client_thread = Thread.new {
        proxy = Net::HTTP.Proxy("127.0.0.1", port, 'user', 'password')
        http = proxy.new("foo.example.org", 8000)
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        begin
          http.start
        rescue EOFError
        end
      }
      server_thread = Thread.new {
        sock = serv.accept
        begin
          proxy_request = sock.gets("\r\n\r\n")
          assert_equal(
            "CONNECT foo.example.org:8000 HTTP/1.1\r\n" +
            "Host: foo.example.org:8000\r\n" +
            "Proxy-Authorization: Basic dXNlcjpwYXNzd29yZA==\r\n" +
            "\r\n",
            proxy_request,
            "[ruby-dev:25673]")
        ensure
          sock.close
        end
      }
      assert_join_threads([client_thread, server_thread])
    }
  end


  def test_https_proxy_rejects_crlf_in_address
    TCPServer.open("127.0.0.1", 0) {|serv|
      _, port, _, _ = serv.addr
      client_thread = Thread.new {
        proxy = Net::HTTP.Proxy("127.0.0.1", port)
        http = proxy.new("foo.example.org\r\nX-Injected: 1\r\nbar.example.org", 8000)
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        assert_raise(ArgumentError) { http.start }
      }
      server_thread = Thread.new {
        sock = serv.accept
        sock.close
      }
      assert_join_threads([client_thread, server_thread])
    }
  end

  def read_fixture(key)
    File.read(File.expand_path("../fixtures/#{key}", __dir__))
  end

  def test_https_proxy_ssl_connection
    TCPServer.open("127.0.0.1", 0) {|tcpserver|
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.key = OpenSSL::PKey.read(read_fixture("server.key"))
      ctx.cert = OpenSSL::X509::Certificate.new(read_fixture("server.crt"))
      serv = OpenSSL::SSL::SSLServer.new(tcpserver, ctx)

      _, port, _, _ = serv.addr
      client_thread = Thread.new {
        proxy = Net::HTTP.Proxy("localhost", port, 'user', 'password', true)
        http = proxy.new("foo.example.org", 8000)
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_NONE
        with_default_cert_store(proxy_cert_store) {
          begin
            http.start
          rescue EOFError
          end
        }
      }
      server_thread = Thread.new {
        sock = serv.accept
        begin
          proxy_request = sock.gets("\r\n\r\n")
          assert_equal(
            "CONNECT foo.example.org:8000 HTTP/1.1\r\n" +
            "Host: foo.example.org:8000\r\n" +
            "Proxy-Authorization: Basic dXNlcjpwYXNzd29yZA==\r\n" +
            "\r\n",
            proxy_request,
            "[ruby-core:96672]")
        ensure
          sock.close
        end
      }
      assert_join_threads([client_thread, server_thread])
    }
  end

  def test_https_proxy_ssl_connection_for_http
    TCPServer.open("127.0.0.1", 0) {|tcpserver|
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.key = OpenSSL::PKey.read(read_fixture("server.key"))
      ctx.cert = OpenSSL::X509::Certificate.new(read_fixture("server.crt"))
      serv = OpenSSL::SSL::SSLServer.new(tcpserver, ctx)

      _, port, _, _ = serv.addr
      client_thread = Thread.new {
        proxy = Net::HTTP.Proxy("localhost", port, 'user', 'password', true)
        http = proxy.new("foo.example.org", 8000)
        with_default_cert_store(proxy_cert_store) {
          http.start {
            assert_equal("1", http.get("/1").body)
            assert_equal("2", http.get("/2").body)
          }
        }
      }
      server_thread = Thread.new {
        sock = serv.accept
        begin
          2.times {|i|
            proxy_request = sock.gets("\r\n\r\n")
            assert_operator(proxy_request, :start_with?,
              "GET http://foo.example.org:8000/#{i + 1} HTTP/1.1\r\n")
            assert_include(proxy_request,
              "\r\nProxy-Authorization: Basic dXNlcjpwYXNzd29yZA==\r\n")
            sock.write("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n#{i + 1}")
          }
        ensure
          sock.close
        end
      }
      assert_join_threads([client_thread, server_thread])
    }
  end

  def test_https_proxy_ssl_untrusted_certificate
    assert_https_proxy_ssl_rejected("localhost", OpenSSL::X509::Store.new)
  end

  def test_https_proxy_ssl_hostname_mismatch
    assert_https_proxy_ssl_rejected("127.0.0.1", proxy_cert_store)
  end

  def test_https_proxy_ssl_ignores_verify_mode
    assert_https_proxy_ssl_rejected("localhost", OpenSSL::X509::Store.new) {|http|
      http.verify_mode = OpenSSL::SSL::VERIFY_NONE
    }
  end

  def assert_https_proxy_ssl_rejected(proxy_address, store)
    TCPServer.open("127.0.0.1", 0) {|tcpserver|
      ctx = OpenSSL::SSL::SSLContext.new
      ctx.key = OpenSSL::PKey.read(read_fixture("server.key"))
      ctx.cert = OpenSSL::X509::Certificate.new(read_fixture("server.crt"))
      serv = OpenSSL::SSL::SSLServer.new(tcpserver, ctx)

      _, port, _, _ = serv.addr
      client_thread = Thread.new {
        proxy = Net::HTTP.Proxy(proxy_address, port, 'user', 'password', true)
        http = proxy.new("foo.example.org", 8000)
        http.use_ssl = true
        yield http if block_given?
        with_default_cert_store(store) {
          assert_raise(OpenSSL::SSL::SSLError) { http.start }
        }
      }
      server_thread = Thread.new {
        proxy_request = begin
          sock = serv.accept
          sock.gets("\r\n\r\n")
        rescue OpenSSL::SSL::SSLError, SystemCallError
          nil
        ensure
          sock&.close
        end
        assert_nil(proxy_request)
      }
      assert_join_threads([client_thread, server_thread])
    }
  end

  def proxy_cert_store
    store = OpenSSL::X509::Store.new
    store.add_cert(OpenSSL::X509::Certificate.new(read_fixture("cacert.pem")))
    store
  end

  def with_default_cert_store(store)
    context_class = OpenSSL::SSL::SSLContext
    default_store = context_class.__send__(:remove_const, :DEFAULT_CERT_STORE)
    context_class.const_set(:DEFAULT_CERT_STORE, store)
    yield
  ensure
    context_class.__send__(:remove_const, :DEFAULT_CERT_STORE)
    context_class.const_set(:DEFAULT_CERT_STORE, default_store)
  end
end
