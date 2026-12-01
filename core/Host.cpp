#include "Engine.hpp"
#include <iostream>
#include <stdexcept>
#include <string>
#include <nlohmann/json.hpp>

int main(int argc, char** argv) {
    if (argc != 3) {
        std::cerr << "Usage: StudioHost <core-resources-directory> <fresh-workspace>\n"
                  << "Reads one JSON command per stdin line and writes one result per stdout line.\n";
        return 2;
    }
    try {
        Studio::Engine engine(argv[1], argv[2]);
        std::string line;
        while (std::getline(std::cin, line)) {
            if (line.empty()) continue;
            try {
                engine.prepare_operation();
                std::cout << engine.execute(line, [](int percent, const std::string& message) {
                    std::cerr << nlohmann::json({{"progress", percent}, {"message", message}}).dump() << '\n';
                }) << std::endl;
            } catch (const std::exception& e) {
                std::cout << nlohmann::json({{"success", false}, {"error", e.what()}}).dump() << std::endl;
            }
        }
        return 0;
    } catch (const std::exception& e) {
        std::cerr << e.what() << '\n';
        return 1;
    }
}
