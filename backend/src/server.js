const app = require("./app");
const config = require("./config/environment");

app.listen(config.port, () => {
    console.log(
        `OnDo Backend running on port ${config.port}`
    );
});